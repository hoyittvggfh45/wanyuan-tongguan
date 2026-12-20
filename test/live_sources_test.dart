import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/live_platform.dart';
import 'package:fqapp/services/live_sources.dart';

void main() {
  test('m3u 解析：EXTINF 标题与分组、非 http 行跳过', () {
    const text = '''
#EXTM3U
#EXTINF:-1 group-title="卫视",央视一套
https://example.test/cctv1.m3u8
#EXTINF:-1,地方台
https://example.test/local.m3u8
notaurl
''';
    final channels = parseM3u(text);
    expect(channels.length, 2);
    expect(channels.first.title, '央视一套');
    expect(channels.first.group, '卫视');
    expect(channels.last.title, '地方台');
  });

  test('内置源：随包资产抽 27 源+原生 2 源共 29，秀果默认', () async {
    // 旧断言认硬编码 28 源表+asset:// 端点，源已改随包站点库
    // 直抽落盘（12.111），测试跟上现行口径（2026-12-15 全区
    // 检查修过期测试，免得红着掩盖真回归）。
    final dir = await Directory.systemTemp.createTemp('live_sources_test');
    addTearDown(() {
      LiveSources.resetBuiltinForTest();
      LiveSources.sqlSources = [];
      dir.delete(recursive: true);
    });
    await LiveSources.ensureBuiltinLoaded(
      assetTextLoader: (asset) => File(asset).readAsString(),
      assetBytesLoader: (asset) => File(asset).readAsBytes(),
      supportDirProvider: () async => dir,
    );
    expect(LiveSources.assetBuiltin, hasLength(27));
    expect(LiveSources.builtin, hasLength(30));
    final ids = LiveSources.builtin.map((source) => source.id).toList();
    expect(ids, containsAll(['whos_lib', 'xiuguo', 'maiyoux', 'bnzb', 'bilibili']));
    expect(LiveSources.defaultSource.id, 'xiuguo');
    expect(LiveSources.byId('xiuguo')!.paginated, false);
    expect(LiveSources.byId('bnzb')!.adult, true);
    expect(LiveSources.byId('bnzb')!.paginated, false);
    final listSource = LiveSources.assetBuiltin.firstWhere(
      (s) => s.protocol == LiveProtocol.list,
    );
    expect(listSource.endpoint, endsWith('.m3u'));
    expect(await File(listSource.endpoint).exists(), isTrue);
    // 成人直播合集（2026-12-15 用户给 m3u 内置）：177 频道，
    // 明确未成年指向的 Teen/Young Girls 频道已剔除不内置。
    final adultIptv = LiveSources.byId('m3u_adult_iptv')!;
    expect(adultIptv.name, '成人直播合集');
    expect(adultIptv.adult, true);
    final channels = await LiveSources.loadBuiltinListChannels(adultIptv);
    expect(channels, hasLength(177));
    expect(
      channels.any(
        (c) => RegExp(
          r'\b(teen|young girls?)\b',
          caseSensitive: false,
        ).hasMatch(c.title),
      ),
      isFalse,
    );
  });

  test('聚合分类解析：失效分类剔除、计数取大', () {
    const body =
        '{"pingtai":[{"address":"cat1","title":"花名1","Number":"0",'
        '"xinimg":""},'
        '{"address":"weishizhibo","title":"卫视","Number":"99"},'
        '{"address":"cat1","title":"花名1","Number":"77"}]}';
    final platforms = parsePingtaiPlatforms(body, 'http://e1');
    expect(platforms.map((p) => p.id), ['cat1']);
    expect(platforms.first.count, 77);
  });

  test('聚合频道解析：央视跳过、rtmp 沉底、重名去重', () {
    const body =
        '{"zhubo":[{"title":"CCTV-1","address":"https://x/cctv.m3u8"},'
        '{"title":"主播A","address":"rtmp://x/a"},'
        '{"title":"主播B","address":"https://x/b.m3u8"},'
        '{"title":"主播B","address":"https://x/b2.m3u8"}]}';
    const source = LiveSource(
      id: 'xiuguo',
      name: '秀果',
      description: '',
      protocol: LiveProtocol.pingtai,
      endpoints: ['http://e1'],
      adult: true,
    );
    final channels = parsePingtaiChannels(
      source,
      const LivePlatform(id: 'cat1', name: '花名1'),
      body,
    );
    expect(channels.map((c) => c.title), ['主播B', '主播A']);
  });

  test('午夜源只含成人源', () {
    // 注入夹具，不依赖内置装载先后（本文件前一测会 reset）。
    LiveSources.sqlSources = const [
      LiveSource(
        id: 'xiuguo',
        name: '秀果',
        description: '',
        protocol: LiveProtocol.pingtai,
        endpoints: ['http://e1'],
        adult: true,
      ),
      LiveSource(
        id: 'maiyoux',
        name: '欲火聚合',
        description: '',
        protocol: LiveProtocol.pingtai,
        endpoints: ['http://e2'],
        adult: true,
      ),
    ];
    addTearDown(() => LiveSources.sqlSources = []);
    expect(
      LiveSources.midnightSources.map((source) => source.id),
      containsAll(['xiuguo', 'maiyoux']),
    );
    expect(
      LiveSources.midnightSources.any((source) => !source.adult),
      false,
    );
  });
}
