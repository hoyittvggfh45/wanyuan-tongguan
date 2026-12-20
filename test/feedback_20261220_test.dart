// 2026-12-20 群反馈两条回归：
// 1. 阿里云盘扫码登录不了——bizExt 是 JSON 字符串旧码只认
//    Map 丢刷新凭证、查询 t 被转字符串服务端不认。
// 2. 外观设置首页按钮及阅读按钮隐藏无效——分组底栏写死
//    五槽不读隐藏集。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/cloud_drive/cloud_providers.dart';
import 'package:fqapp/services/bottom_nav_prefs.dart';
import 'package:fqapp/widgets/grouped_bottom_nav_bar.dart';

http.Response _json(Object body) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  200,
  headers: const {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  group('阿里云盘扫码登录', () {
    test('LOGINED bizExt 字符串形态拿到凭证，查询 t 按数字发', () async {
      final requests = <http.Request>[];
      final client = http_testing.MockClient((request) async {
        requests.add(request);
        if (request.url.path.contains('qrcode/query')) {
          return _json({
            'content': {
              'data': {
                'status': 'LOGINED',
                'bizExt': jsonEncode({
                  'pds_login_result': {
                    'refreshToken': 'rt-1',
                    'accessToken': 'at-1',
                  },
                }),
              },
            },
          });
        }
        // auth.aliyundrive.com/v2/account/token 换取
        return _json({
          'access_token': 'at-2',
          'refresh_token': 'rt-2',
          'default_drive_id': 'drive-1',
        });
      });
      final session = QrLoginSession(
        qrContent: 'https://passport.aliyundrive.com/qrcodeCheck.htm?lgToken=x',
        qrImageUrl: '',
        message: '',
        state: const {'t': '1797735377798', 'ck': 'ck-1'},
        expiresAt: DateTime.now().add(const Duration(minutes: 2)),
      );
      final result = await AliyunProvider().pollQrLogin(client, session);
      expect(result.status, QrPollStatus.success);
      expect(result.credentials?.fields['refresh_token'], 'rt-2');
      expect(result.credentials?.fields['drive_id'], 'drive-1');
      final queryBody = jsonDecode(requests.first.body) as Map;
      expect(queryBody['t'], 1797735377798, reason: 't 必须按数字发');
    });

    test('换取失败时用登录结果自带凭证兜底', () async {
      final client = http_testing.MockClient((request) async {
        if (request.url.path.contains('qrcode/query')) {
          return _json({
            'content': {
              'data': {
                'status': 'LOGINED',
                'bizExt': jsonEncode({
                  'pds_login_result': {
                    'refreshToken': 'rt-1',
                    'accessToken': 'at-1',
                    'defaultDriveId': 'drive-9',
                  },
                }),
              },
            },
          });
        }
        return http.Response('{}', 500);
      });
      final session = QrLoginSession(
        qrContent: '',
        qrImageUrl: '',
        message: '',
        state: const {'t': '1', 'ck': 'ck'},
        expiresAt: DateTime.now().add(const Duration(minutes: 2)),
      );
      final result = await AliyunProvider().pollQrLogin(client, session);
      expect(result.status, QrPollStatus.success);
      expect(result.credentials?.fields['drive_id'], 'drive-9');
    });
  });

  group('底栏隐藏生效', () {
    test('分组槽位：藏首页/阅读组钮/阅读核心全藏都消失', () {
      const base = BottomNavState.defaults;
      expect(groupedMainSlotIds(base), [
        'home',
        'media',
        'drama',
        'reading',
        'mine',
      ]);
      final noHome = BottomNavState(
        order: base.order,
        hidden: {...base.hidden, 'home'},
      );
      expect(groupedMainSlotIds(noHome), isNot(contains('home')));
      final noReading = BottomNavState(
        order: base.order,
        hidden: {...base.hidden, 'reading'},
      );
      expect(groupedMainSlotIds(noReading), isNot(contains('reading')));
      final noNovels = BottomNavState(
        order: base.order,
        hidden: {...base.hidden, 'novel', 'comic', 'listen'},
      );
      expect(groupedMainSlotIds(noNovels), isNot(contains('reading')));
      // 只藏小说阅读钮还在（漫画/听书可达），组内不显小说。
      final noNovel = BottomNavState(
        order: base.order,
        hidden: {...base.hidden, 'novel'},
      );
      expect(groupedMainSlotIds(noNovel), contains('reading'));
      final shown = bottomNavGroupShownTabIds(noNovel, kBottomNavGroups[1]);
      expect(shown, isNot(contains('novel')));
      expect(shown, containsAll(['comic', 'listen', 'library']));
    });

    test('组钮隐藏落盘读回还在，藏空底栏被拦', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = BottomNavPrefs();
      await prefs.load();
      expect(await prefs.hide('reading'), isTrue);
      expect(await prefs.hide('home'), isTrue);
      final prefs2 = BottomNavPrefs();
      final state = await prefs2.load();
      expect(state.hidden, containsAll(['reading', 'home']));
      expect(groupedMainSlotIds(state), isNot(contains('reading')));
      // 继续藏到最后一个槽位被拦。
      await prefs2.hide('media');
      await prefs2.hide('drama');
      expect(await prefs2.hide('mine'), isFalse);
    });

    testWidgets('分组底栏藏首页与阅读后按钮消失', (tester) async {
      const base = BottomNavState.defaults;
      final state = BottomNavState(
        order: base.order,
        hidden: {...base.hidden, 'home', 'reading'},
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: GroupedBottomNavBar(
              selectedId: 'film',
              selectedColor: Colors.amber,
              unselectedColor: Colors.white70,
              indicatorColor: Colors.white24,
              onSelect: (_) {},
              navState: state,
            ),
          ),
        ),
      );
      expect(find.text('首页'), findsNothing);
      expect(find.text('阅读'), findsNothing);
      expect(find.text('多媒体'), findsOneWidget);
      expect(find.text('我的'), findsOneWidget);
    });
  });
}
