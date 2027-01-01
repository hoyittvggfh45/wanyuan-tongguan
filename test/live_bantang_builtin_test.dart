import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/builtin_bantang_live.dart';
import 'package:fqapp/services/live_api.dart';
import 'package:fqapp/services/live_bantang.dart';
import 'package:fqapp/services/live_platform.dart';
import 'package:fqapp/services/live_sources.dart';

void main() {
  group('半糖直播内置（2026-12-20 用户令内置到直播区要能播放）', () {
    test('直播内置表常驻半糖：api 型、成人门控、默认源不变', () {
      final bantang = LiveSources.byId(builtinBantangLiveId);
      expect(bantang, isNotNull);
      expect(bantang!.name, '半糖直播');
      expect(bantang.protocol, LiveProtocol.api);
      expect(bantang.adult, isTrue);
      expect(bantang.builtin, isTrue);
      // 直播常驻不随 18 开关藏（2026-12-20 定版）；默认源仍秀果。
      expect(
        LiveSources.visibleBuiltin(adultEnabled: false).map((s) => s.id),
        contains(builtinBantangLiveId),
      );
      expect(
        LiveSources.visibleBuiltin(adultEnabled: true).map((s) => s.id),
        contains(builtinBantangLiveId),
      );
      expect(LiveSources.defaultSourceFor(adultEnabled: true).id, 'xiuguo');
      // 顺序：夜色/青橙/半糖三源置顶（2027-01-01 用户令），
      // 其后 27 源，哔哩哔哩殿后。
      final ids = LiveSources.builtin.map((s) => s.id).toList();
      expect(ids.take(3).toList(), [
        'yese_live',
        'qingcheng_live',
        builtinBantangLiveId,
      ]);
      expect(ids[3], 'xiuguo');
      expect(ids.last, 'bilibili');
    });

    test('分类静态两档公开房/收费房，不联网', () async {
      final platforms = await fetchApiPlatforms(
        LiveSources.byId(builtinBantangLiveId)!,
      );
      expect(platforms.map((p) => p.id), ['public', 'paid']);
      expect(platforms.map((p) => p.name), ['公开房', '收费房']);
    });

    test('内嵌 py 源码完整：sha 对账、协议件齐、无品牌推广', () {
      final source = builtinBantangLiveSource();
      expect(
        sha256.convert(utf8.encode(source)).toString(),
        builtinBantangLiveSha256,
      );
      for (final marker in [
        'class Spider',
        'def categoryContent',
        'def playerContent',
        '/api/tourist_login',
        '/api/live/room/list',
        '/api/live/room/detail',
        'PLAT_ID = "449"',
      ]) {
        expect(source, contains(marker), reason: marker);
      }
      expect(source, isNot(contains('蝴蝶')));
      expect(source, isNot(contains('tvshare')));
      expect(source, contains('PLAY_FROM = "直播"'));
    });

    test('房间列表回包映射频道：token 存房间号、封面备注带齐', () {
      final channels = parseBantangChannels({
        'list': [
          {
            'vod_id': '249',
            'vod_name': '主播甲',
            'vod_pic': 'https://img.example/a.jpg',
            'vod_remarks': '半糖直播 | 123人在线',
          },
          {'vod_id': '', 'vod_name': '无号房'},
          {'vod_id': '250', 'vod_name': '', 'vod_pic': '', 'vod_remarks': ''},
        ],
        'page': 1,
        'pagecount': 9,
      }, const LivePlatform(id: 'public', name: '公开房'));
      expect(channels, hasLength(2));
      expect(channels.first.title, '主播甲');
      expect(channels.first.token, '249');
      expect(channels.first.url, isEmpty);
      expect(channels.first.group, '公开房');
      expect(channels.first.sourceId, builtinBantangLiveId);
      expect(channels.first.cover, 'https://img.example/a.jpg');
      expect(channels.first.subtitle, contains('123人在线'));
      expect(channels.last.title, '半糖直播间 250');
    });

    test('列表失败 msg 明示抛出，不静默空', () {
      expect(
        () => parseBantangChannels({
          'list': [],
          'msg': '公开房列表加载失败（code=0），请稍后重试',
        }, const LivePlatform(id: 'public', name: '公开房')),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('公开房列表加载失败'),
          ),
        ),
      );
      // 真空房（无 msg）回空表，页面自动切分类。
      expect(
        parseBantangChannels({
          'list': [],
        }, const LivePlatform(id: 'paid', name: '收费房')),
        isEmpty,
      );
    });

    test('取流回包：直链认、msg 明示、无流兜底文案', () {
      expect(
        parseBantangPlayUrl({
          'parse': 0,
          'url': 'http://x.example/live/633435848.flv',
          'header': {'User-Agent': 'Dart/3.3 (dart:io)'},
        }),
        'http://x.example/live/633435848.flv',
      );
      expect(
        () => parseBantangPlayUrl({'parse': 0, 'msg': '该房间暂无可用直播流'}),
        throwsA(isA<StateError>()),
      );
      expect(
        () => parseBantangPlayUrl({'parse': 0}),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('暂无可用直播流'),
          ),
        ),
      );
    });
  });
}
