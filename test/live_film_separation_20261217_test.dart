import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/video_page.dart';
import 'package:fqapp/services/live_sources.dart';
import 'package:fqapp/services/source_registry.dart';

// 2026-12-17 用户令：直播只是直播内置、和影视区分开。
// 安装时直播有内置源、插件市场装完就不见——定根是直播表
// 与影视站点库耦合（sqlSources 并入、热库重抽、弹窗等影视
// 装载）。本测锁分离口径。
void main() {
  tearDown(() {
    LiveSources.resetBuiltinForTest();
    LiveSources.sqlSources = [];
  });

  LiveSource src(String id) => LiveSource(
        id: id,
        name: id,
        description: '',
        protocol: LiveProtocol.list,
        endpoints: ['/tmp/$id.m3u'],
        adult: true,
      );

  test('随包直播内置抽齐后，影视站点库 sqlSources 不并入不覆盖', () {
    LiveSources.assetBuiltin = [src('xiuguo'), src('m3u_zhubo')];
    LiveSources.assetBuiltinExpected = 2;
    // 市场装完影视站表覆盖：sqlSources 被清零或换成别的行，
    // 直播内置表必须原样。
    LiveSources.sqlSources = [];
    expect(
      LiveSources.builtin.map((s) => s.id),
      ['whos_lib', 'xiuguo', 'm3u_zhubo', 'bilibili'],
    );
    LiveSources.sqlSources = [src('market_film_row')];
    expect(
      LiveSources.builtin.map((s) => s.id),
      ['whos_lib', 'xiuguo', 'm3u_zhubo', 'bilibili'],
    );
    expect(LiveSources.defaultSource.id, 'xiuguo');
  });

  test('随包抽取整表失败时目录兜底补齐 31 源、sqlSources 同 id 优先', () {
    // 2026-12-17 147 真机：抽取未齐打开直播只剩原生两源。
    // 新口径同步目录补齐，sqlSources 的同 id 行（落盘端点）
    // 优先于目录占位行，市场行不混进直播表。
    LiveSources.assetBuiltin = [];
    LiveSources.sqlSources = [src('xiuguo'), src('market_film_row')];
    final ids = LiveSources.builtin.map((s) => s.id).toList();
    expect(ids, hasLength(32));
    expect(ids.first, 'yese_live');
    expect(ids.take(4).toList(),
        ['yese_live', 'qingcheng_live', 'bantang_live', 'xiuguo']);
    expect(ids.last, 'bilibili');
    expect(ids, isNot(contains('market_film_row')));
    expect(LiveSources.byId('xiuguo')?.endpoint, '/tmp/xiuguo.m3u');
  });

  test('影视区硬排除直播内置 id 与 live 类型行', () {
    expect(isFilmVideoSite('xiuguo', '秀果'), isFalse);
    expect(isFilmVideoSite('m3u_adult_iptv', '成人直播合集'), isFalse);
    expect(isFilmVideoSite('whos_lib', '内置片库'), isFalse);
    expect(isFilmVideoSite('bilibili', '哔哩哔哩'), isFalse);
    expect(isFilmVideoSite('some_film', '某影视站'), isTrue);
    const liveRow = SourceEntry(
      id: 'market_live',
      name: '市场直播',
      kind: SourceKind.pyImport,
      extra: {'contentType': 'live', 'siteZone': 'plugin'},
    );
    const filmRow = SourceEntry(
      id: 'market_film',
      name: '市场影视',
      kind: SourceKind.pyImport,
      extra: {'contentType': 'video', 'siteZone': 'plugin'},
    );
    expect(
      videoPagePlayableSites([liveRow, filmRow]).map((e) => e.id),
      ['market_film'],
    );
    expect(builtinLiveSourceIds, hasLength(27));
  });
}
