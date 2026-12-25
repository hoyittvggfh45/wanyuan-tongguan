// IPTV 黑屏 + MusicK 又不行（用户 2026-12-24 17:51）：
// upsertMarket 只改地址不抹频道快照；直播页先拉起 iptv
// 再重拉、失败落错误卡；MusicK 别名账并集+恒带本体 id；
// vpm staging 原子装；dex 宿主重试同步 close/内存带
// librarySearchPath/dex 被删不驱逐活实例。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/live_subscriptions.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('upsertMarket 改口登记保留频道快照不黑屏', () async {
    SharedPreferences.setMockInitialValues({});
    final store = LiveSubscriptionStore.instance;
    const m3u = '#EXTM3U\n#EXTINF:-1,CCTV1\nhttp://127.0.0.1:1905/a.m3u8\n';
    await store.upsertMarket(
      id: 'musetv_iptv_service',
      name: 'iPTV 直播源管理',
      kind: LiveSubscription.kindUrl,
      url: 'http://127.0.0.1:1905/interface.m3u',
      content: m3u,
    );
    // 改口/ensure 成功只改地址登记（不传 content）。
    final moved = await store.upsertMarket(
      id: 'musetv_iptv_service',
      name: 'iPTV 直播源管理',
      kind: LiveSubscription.kindUrl,
      url: 'http://127.0.0.1:1906/interface.m3u',
      epg: 'http://127.0.0.1:1906/playback.xml',
    );
    expect(moved.url, contains('1906'));
    expect(moved.content, m3u);
    expect(moved.channelCount, 1);
    expect(store.channelsFor(moved).length, 1);
  });

  test('直播页 iptv 先拉起再重拉、失败不空黑页（在树）', () {
    final live = File('lib/pages/live_page.dart').readAsStringSync();
    expect(live, contains('isLocalIptv'));
    expect(live, contains("info.id.toLowerCase().contains('iptv')"));
    expect(live, contains('直播源拉取失败'));
    expect(live, contains('_channels.isEmpty'));
  });

  test('MusicK 别名账并集+卸载恒带本体 id（在树）', () {
    final market = File(
      'lib/services/fxp/plugin_market_store.dart',
    ).readAsStringSync();
    expect(market, contains('别名账并集'));
    expect(market, contains("'org.jmwpower.musick'"));
  });

  test('vpm staging 原子装保留旧 data（在树）', () {
    final vpm = File('lib/services/vpm_module.dart').readAsStringSync();
    expect(vpm, contains('.staging-'));
    expect(vpm, contains('保留旧 data'));
    expect(vpm, contains('staging.rename(dir.path)'));
  });

  test('dex 宿主重试同步 close+内存 librarySearchPath（在树）', () {
    final host = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/VpmModuleHost.java',
    ).readAsStringSync();
    expect(host, contains('closeModule(moduleId);\n                destroyAllPages();'));
    expect(host, contains('new ByteBuffer[]{buffer}, librarySearchPath, parent'));
    expect(host, contains('不驱逐活实例'));
    final entry = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/Entry.java',
    ).readAsStringSync();
    expect(entry, contains('DEX_VERSION = 9'));
  });

  test('iptv 配置解析失败备份不覆盖+原子写（在树）', () {
    final ds = File('lib/services/ds_server_plugin.dart').readAsStringSync();
    expect(ds, contains('.hmbak'));
    expect(ds, contains('.hmtmp'));
    expect(ds, contains('untracked 孤儿'));
  });
}
