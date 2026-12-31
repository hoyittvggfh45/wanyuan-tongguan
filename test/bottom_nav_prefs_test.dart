import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/bottom_nav_prefs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('无键时是默认态：测试版界面默认序、默认隐藏演员库/直播/书架', () async {
    final prefs = BottomNavPrefs();
    final state = await prefs.load();
    expect(state.order, kBottomNavDefaultOrder);
    expect(state.hidden, {'actress', 'live', 'library'});
    expect(prefs.visibleIds, [
      'home',
      'novel',
      'drama',
      'film',
      'comic',
      'listen',
      'cloud',
      'mine',
    ]);
  });

  test('order/hidden 落盘后新实例重载一致', () async {
    final prefs = BottomNavPrefs();
    await prefs.load();
    await prefs.hide('live');
    await prefs.move('mine', 0);
    final raw = await SharedPreferences.getInstance();
    expect(raw.getStringList(kBottomNavHiddenKey), ['actress', 'live', 'library']);

    final reloaded = BottomNavPrefs();
    final state = await reloaded.load();
    expect(state, prefs.state);
    expect(reloaded.visibleIds, isNot(contains('live')));
    expect(reloaded.visibleIds.first, 'mine');
  });

  test('hide/restore 往返：恢复回到 order 里的原位置', () async {
    final prefs = BottomNavPrefs();
    await prefs.load();
    expect(await prefs.hide('drama'), isTrue);
    expect(prefs.visibleIds, [
      'home',
      'novel',
      'film',
      'comic',
      'listen',
      'cloud',
      'mine',
    ]);
    await prefs.restore('drama');
    expect(prefs.visibleIds, [
      'home',
      'novel',
      'drama',
      'film',
      'comic',
      'listen',
      'cloud',
      'mine',
    ]);
    expect(prefs.state.order, kBottomNavDefaultOrder);
    expect(prefs.state.hidden, {'actress', 'live', 'library'});
  });

  test('reset 回默认并清掉两键', () async {
    final prefs = BottomNavPrefs();
    await prefs.load();
    await prefs.hide('home');
    await prefs.move('live', 0);
    await prefs.reset();
    expect(prefs.state, BottomNavState.defaults);
    final raw = await SharedPreferences.getInstance();
    expect(raw.getStringList(kBottomNavOrderKey), isNull);
    expect(raw.getStringList(kBottomNavHiddenKey), isNull);
  });

  test('hide 最后一个可见页签被守卫拦住且不落盘', () async {
    final prefs = BottomNavPrefs();
    await prefs.load();
    for (final id in [
      'home',
      'novel',
      'drama',
      'film',
      'comic',
      'listen',
      'cloud',
    ]) {
      expect(await prefs.hide(id), isTrue);
    }
    expect(prefs.visibleIds, ['mine']);
    expect(await prefs.hide('mine'), isFalse);
    expect(prefs.visibleIds, ['mine']);
    final raw = await SharedPreferences.getInstance();
    expect(raw.getStringList(kBottomNavHiddenKey), hasLength(10));
  });

  test('resolve 合并：缺失 id 补末尾、未知 id 丢弃', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      kBottomNavOrderKey: ['home', 'unknown_id'],
      kBottomNavHiddenKey: ['nope', 'live'],
    });
    final prefs = BottomNavPrefs();
    final state = await prefs.load();
    // 覆盖装旧正式序存量：新页签按默认槽位补齐，旧相对序不动。
    expect(state.order, [
      'home',
      'novel',
      'drama',
      'film',
      'comic',
      'listen',
      'actress',
      'live',
      'library',
      'cloud',
      'mine',
    ]);
    expect(state.hidden, {'live'});
    expect(prefs.visibleIds, [
      'home',
      'novel',
      'drama',
      'film',
      'comic',
      'listen',
      'actress',
      'library',
      'cloud',
      'mine',
    ]);
  });

  test('move 带隐藏项：可见项重排，隐藏项相对位置不变', () async {
    final prefs = BottomNavPrefs();
    await prefs.load();
    await prefs.hide('drama');
    await prefs.move('mine', 0);
    // 可见序列把 mine 移到首位后按旧槽位填回，drama 仍占原位。
    expect(prefs.state.order, [
      'mine',
      'home',
      'drama',
      'novel',
      'film',
      'comic',
      'actress',
      'live',
      'library',
      'listen',
      'cloud',
    ]);
    expect(prefs.state.order.indexOf('drama'), 2);
    expect(prefs.visibleIds, [
      'mine',
      'home',
      'novel',
      'film',
      'comic',
      'listen',
      'cloud',
    ]);
  });

  test('网盘在底部导航：默认序含 cloud 且存量顺序补到默认槽位', () async {
    expect(kBottomNavDefaultOrder, contains('cloud'));
    SharedPreferences.setMockInitialValues(<String, Object>{
      kBottomNavOrderKey: ['home', 'drama', 'actress', 'live', 'library', 'mine'],
    });
    final prefs = BottomNavPrefs();
    final state = await prefs.load();
    expect(state.order.indexOf('cloud'),
        kBottomNavDefaultOrder.indexOf('cloud'));
    expect(prefs.visibleIds, contains('cloud'));
  });

  test('导航样式：鉴权版默认分组，切弧形落盘重载还在', () async {
    // 本测试构建不带 HMYS_TEST，即鉴权版口径：默认分组导航，
    // 用户令鉴权版也要支持切换到弧形。
    expect(kBottomNavDefaultStyle, BottomNavStyle.grouped);
    final prefs = BottomNavPrefs();
    await prefs.load();
    expect(prefs.style, BottomNavStyle.grouped);
    await prefs.setStyle(BottomNavStyle.arc);
    expect(prefs.style, BottomNavStyle.arc);
    final raw = await SharedPreferences.getInstance();
    expect(raw.getString(kBottomNavStyleKey), 'arc');

    final reloaded = BottomNavPrefs();
    await reloaded.load();
    expect(reloaded.style, BottomNavStyle.arc);

    await reloaded.setStyle(BottomNavStyle.grouped);
    expect(reloaded.style, BottomNavStyle.grouped);
    expect(raw.getString(kBottomNavStyleKey), 'grouped');
  });

  test('导航样式：坏存量回落默认，reset 回本版默认并清键', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      kBottomNavStyleKey: 'nope',
    });
    final prefs = BottomNavPrefs();
    await prefs.load();
    expect(prefs.style, kBottomNavDefaultStyle);
    expect(
      resolveBottomNavStyle('arc', fallback: BottomNavStyle.grouped),
      BottomNavStyle.arc,
    );
    expect(
      resolveBottomNavStyle(null, fallback: BottomNavStyle.arc),
      BottomNavStyle.arc,
    );

    await prefs.setStyle(BottomNavStyle.arc);
    await prefs.reset();
    expect(prefs.style, kBottomNavDefaultStyle);
    final raw = await SharedPreferences.getInstance();
    expect(raw.getString(kBottomNavStyleKey), isNull);
  });

  test('move 到末尾与越界下标夹紧', () async {
    final prefs = BottomNavPrefs();
    await prefs.load();
    await prefs.move('mine', 99);
    expect(prefs.visibleIds.last, 'mine');
    await prefs.move('mine', -5);
    expect(prefs.visibleIds.first, 'mine');
  });

  test('底栏模块钮逐个隐藏：默认全显、落盘重载、reset 清除', () async {
    final prefs = BottomNavPrefs();
    await prefs.load();
    expect(prefs.hiddenModuleIds, isEmpty);
    const installed = [
      (id: 'org.local.ktv', title: '唱KTV'),
      (id: 'epg', title: 'EPG'),
      (id: 'iptv', title: 'iPTV'),
    ];
    expect(
      bottomNavModuleTabs(installed).values.expand((e) => e).length,
      3,
    );
    await prefs.setModuleHidden('epg', true);
    await prefs.setModuleHidden('iptv', true);
    final tabs = bottomNavModuleTabs(
      installed,
      hiddenModuleIds: prefs.hiddenModuleIds,
    );
    expect(
      tabs.values.expand((e) => e).map((t) => t.id),
      ['org.local.ktv'],
    );
    final reloaded = BottomNavPrefs();
    await reloaded.load();
    expect(reloaded.hiddenModuleIds, {'epg', 'iptv'});
    await reloaded.setModuleHidden('epg', false);
    expect(reloaded.isModuleHidden('epg'), isFalse);
    await reloaded.reset();
    expect(reloaded.hiddenModuleIds, isEmpty);
    final raw = await SharedPreferences.getInstance();
    expect(raw.getStringList(kBottomNavHiddenModulesKey), isNull);
  });
}
