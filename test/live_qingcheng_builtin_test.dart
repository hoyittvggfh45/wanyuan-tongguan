import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/live_platform.dart';
import 'package:fqapp/services/live_qingcheng.dart';
import 'package:fqapp/services/live_sources.dart';

void main() {
  group('青橙直播内置（2026-12-27 逆向聚合资源、直播进直播区）', () {
    test('直播内置表常驻青橙：api 型、成人标注、默认源不变、共 31 源', () {
      final source = LiveSources.byId(qingchengLiveId);
      expect(source, isNotNull);
      expect(source!.name, '青橙直播');
      expect(source.protocol, LiveProtocol.api);
      expect(source.adult, isTrue);
      expect(source.builtin, isTrue);
      expect(LiveSources.builtin, hasLength(31));
      expect(LiveSources.defaultSourceFor(adultEnabled: true).id, 'xiuguo');
      final ids = LiveSources.builtin.map((s) => s.id).toList();
      expect(ids.last, 'bilibili');
      expect(ids.indexOf(qingchengLiveId), ids.length - 3);
    });

    test('nplayFlv 解密：Base64+AES-128-ECB 还原 FLV 直链，坏串回空', () {
      expect(
        decryptQingchengPlay(
          'ppY1YlNVakVgRd2MnV8DxnSXby+en9MasMwnyyl0ArDyi0o0vxieRqwChzehxi5u',
        ),
        'https://example.com/live/room1.flv?token=abc',
      );
      expect(decryptQingchengPlay(''), '');
      expect(decryptQingchengPlay('!!!not-base64!!!'), '');
    });

    test('分类解析：全部档打头、彩票广告类整类过滤、去重', () {
      final platforms = parseQingchengPlatforms({
        'code': 0,
        'data': [
          {'classfy': 1, 'title': '热门推荐'},
          {'classfy': 2, 'title': '彩票直播'},
          {'classfy': 3, 'title': '性感女神'},
          {'classfy': 1, 'title': '热门推荐'},
          {'classfy': '', 'title': '无号类'},
        ],
      });
      expect(platforms.map((p) => p.id), ['all', '1', '3']);
      expect(platforms.map((p) => p.name), ['全部', '热门推荐', '性感女神']);
    });

    test('房间解析：解密直链、付费标注、广告房过滤、观看降序、去重', () {
      final channels = parseQingchengChannels({
        'code': 0,
        'data': {
          'data': [
            {
              'id': 'r1',
              'hostName': '主播甲',
              'title': '晚间秀场',
              'liveImage': 'https://img.example/1.jpg',
              'watchNumber': '1.2万',
              'isLivePay': 0,
              'nplayFlv':
                  'ppY1YlNVakVgRd2MnV8DxnSXby+en9MasMwnyyl0ArDyi0o0vxieRqwChzehxi5u',
            },
            {
              'id': 'r2',
              'hostName': '主播乙',
              'title': '收费专场',
              'liveImage': 'https://img.example/2.jpg',
              'watchNumber': 300,
              'isLivePay': 1,
              'liveFee': 10,
              'nplayFlv':
                  'ppY1YlNVakVgRd2MnV8Dxt5uoUvBv5LlC9EjH8twL9emDWrfy1pPpfzf0ugFLTi0',
            },
            {
              'id': 'r3',
              'hostName': '引流号',
              'title': '快三回血加微信',
              'watchNumber': 99999,
              'nplayFlv':
                  'ppY1YlNVakVgRd2MnV8DxnSXby+en9MasMwnyyl0ArDyi0o0vxieRqwChzehxi5u',
            },
            {
              'id': 'r1',
              'hostName': '主播甲',
              'title': '重复房',
              'watchNumber': 5,
              'nplayFlv':
                  'ppY1YlNVakVgRd2MnV8Dxt5uoUvBv5LlC9EjH8twL9emDWrfy1pPpfzf0ugFLTi0',
            },
            {'id': 'r4', 'hostName': '无流房', 'title': '没地址', 'nplayFlv': ''},
          ],
        },
      }, const LivePlatform(id: '1', name: '热门推荐'));
      expect(channels, hasLength(2));
      expect(channels.first.token, 'r1');
      expect(
        channels.first.url,
        'https://example.com/live/room1.flv?token=abc',
      );
      expect(channels.first.cover, 'https://img.example/1.jpg');
      expect(channels.first.headers['Referer'], 'https://qc.meiaingfive.com/');
      expect(channels.last.title, '[收费] 收费专场');
      expect(channels.last.subtitle, contains('收费房'));
    });
  });
}
