import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_sites.dart' show DramaSiteCategory;
import 'package:fqapp/services/hope_plugin.dart';

List<int> hopeZip({
  String id = 'demo',
  Map<String, dynamic> manifestExtra = const {},
  String script = 'module.exports = {};',
}) {
  final manifest = {
    'id': id,
    'name': '演示站',
    'version': '1.0.0',
    'runtime': 'js',
    'api': 1,
    'adult': false,
    'capabilities': ['search'],
    'baseUrl': 'https://example.com',
    ...manifestExtra,
  };
  final archive = Archive()
    ..addFile(
      ArchiveFile.string('manifest.json', jsonEncode(manifest)),
    )
    ..addFile(ArchiveFile.string('main.js', script));
  return ZipEncoder().encode(archive);
}

void main() {
  group('Hope 包解析', () {
    test('单站 zip 解析 manifest 与脚本', () {
      final bundles = parseHopeBundles(hopeZip());
      expect(bundles, hasLength(1));
      expect(bundles.single.manifest.id, 'demo');
      expect(bundles.single.manifest.contentType, 'video');
      expect(bundles.single.script, contains('module.exports'));
    });

    test('合包 zip 套 zip 全量解析、同 id 去重', () {
      final inner1 = hopeZip(id: 'a');
      final inner2 = hopeZip(id: 'b', manifestExtra: {'novel': true});
      final innerDup = hopeZip(id: 'a');
      final archive = Archive()
        ..addFile(ArchiveFile.bytes('a.zip', inner1))
        ..addFile(ArchiveFile.bytes('b.zip', inner2))
        ..addFile(ArchiveFile.bytes('a2.zip', innerDup));
      final bundles = parseHopeBundles(ZipEncoder().encode(archive));
      expect(bundles.map((b) => b.manifest.id), containsAll(['a', 'b']));
      expect(bundles, hasLength(2));
      final novel = bundles.firstWhere((b) => b.manifest.id == 'b');
      expect(novel.manifest.contentType, 'novel');
    });

    test('形态标记映射内容类型', () {
      expect(
        parseHopeBundles(
          hopeZip(manifestExtra: {'comic': true}),
        ).single.manifest.contentType,
        'comic',
      );
      expect(
        parseHopeBundles(
          hopeZip(manifestExtra: {'image': true}),
        ).single.manifest.contentType,
        'comic',
      );
      // B6：直播标记登记成 live，不再吞成 video 混进影视区
      // （直播区只认随包内置 29 源，组表侧排除 live 行）。
      expect(
        parseHopeBundles(
          hopeZip(manifestExtra: {'live': true}),
        ).single.manifest.contentType,
        'live',
      );
    });

    test('非 Hope zip 认不出', () {
      final archive = Archive()
        ..addFile(ArchiveFile.string('readme.txt', 'hello'));
      final bytes = ZipEncoder().encode(archive);
      expect(parseHopeBundles(bytes), isEmpty);
      expect(looksLikeHopeBundle(bytes), isFalse);
      expect(looksLikeHopeBundle(hopeZip()), isTrue);
    });
  });

  group('Hope 驱动脚本', () {
    test('垫片+插件+驱动组装，状态与设置注入', () {
      final bundle = parseHopeBundles(
        hopeZip(
          manifestExtra: {
            'settings': [
              {'id': 'quality', 'default': 'hd'},
            ],
          },
          script: 'module.exports = { categories: () => [] };',
        ),
      ).single;
      final script = buildHopeDriverScript(
        bundle: bundle,
        op: 'categories',
        args: const [],
        state: const {
          'cache': {'k': 1},
        },
      );
      expect(script, contains('var host = {'));
      expect(script, contains('__hopeSource = "demo"'));
      expect(script, contains('"quality":"hd"'));
      expect(script, contains("plugin['categories']"));
      expect(script, contains('module.exports = { categories'));
    });
  });

  group('Hope 媒体映射', () {
    test('resolveMedia 回包主线路+备选+头透传', () {
      final source = hopeMediaToPlaySource({
        'url': 'https://cdn.example.com/a.m3u8',
        'referer': 'https://example.com/',
        'credentials': {
          'userAgent': 'UA-X',
          'cookie': 'a=1',
          'origin': 'https://example.com',
        },
        'variants': [
          {
            'url': 'https://cdn.example.com/b.m3u8',
            'label': '720p',
            'referer': 'https://example.com/2',
          },
          {'url': 'https://cdn.example.com/a.m3u8', 'label': '重复'},
        ],
      });
      expect(source.url, 'https://cdn.example.com/a.m3u8');
      expect(source.headers['User-Agent'], 'UA-X');
      expect(source.headers['Referer'], 'https://example.com/');
      expect(source.headers['Cookie'], 'a=1');
      // 91Porn credentials.origin 此前被丢，与探流口径不一致。
      expect(source.headers['Origin'], 'https://example.com');
      expect(source.variants, hasLength(1));
      expect(source.variants.single.name, '720p');
      expect(
        source.variants.single.headers['Referer'],
        'https://example.com/2',
      );
    });

    test('manifest authUrl 与登录错判定（91Porn 近期片登录锁）', () {
      final bundles = parseHopeBundles(
        hopeZip(
          manifestExtra: {
            'authUrl': 'https://91porn.com/login.php',
            'auth': {'type': 'browser', 'url': 'https://91porn.com/login.php'},
          },
        ),
      );
      expect(bundles.single.manifest.authUrl, 'https://91porn.com/login.php');
      expect(
        HopeContentClient.isLoginOrChallengeError(
          HopePluginFailure('91Porn 近期影片需登入，請到「我的 › 模組」'),
        ),
        isTrue,
      );
      expect(
        HopeContentClient.isLoginOrChallengeError(
          HopePluginFailure('91Porn CF_CHALLENGE：站點要求行為驗證'),
        ),
        isTrue,
      );
      expect(
        HopeContentClient.isLoginOrChallengeError(
          HopePluginFailure('91Porn 請求失敗（HTTP 500）'),
        ),
        isFalse,
      );
    });

    test('无可播地址诚实报错', () {
      expect(
        () => hopeMediaToPlaySource({'url': ''}),
        throwsA(isA<HopePluginFailure>()),
      );
    });

    test('章节编码往返', () {
      final encoded = HopeContentClient.encodeChapter('drama1', {
        'id': 'c1',
        'pageUrl': 'https://example.com/p/1',
        'currentEpisode': 3,
      });
      final decoded = HopeContentClient.decodeChapter(encoded);
      expect(decoded, isNotNull);
      expect(decoded!.dramaId, 'drama1');
      expect(decoded.chapter['currentEpisode'], 3);
      expect(HopeContentClient.decodeChapter('https://x'), isNull);
    });
  });

  group('Hope 仓库', () {
    test('安装落盘+清单+卸载（probe 用注入 eval）', () async {
      final root = await Directory.systemTemp.createTemp('hope_store_test');
      addTearDown(() => root.delete(recursive: true));
      final store = HopePluginStore(rootOverride: root);
      // installBytes 内部 probe 走真桥，单测环境无桥会失败；
      // 这里关 probe 验落盘链，probe 形状由驱动脚本测试覆盖。
      final result = await store.installBytes(
        hopeZip(id: 'demo1'),
        probe: false,
      );
      expect(result.installed, hasLength(1));
      final listed = await store.listInstalled();
      expect(listed.single.id, 'demo1');
      final bundle = await store.readBundle('demo1');
      expect(bundle, isNotNull);
      await store.saveState('demo1', {'cache': {}});
      expect(await store.loadState('demo1'), isNotEmpty);
      await store.uninstall('demo1');
      expect(await store.listInstalled(), isEmpty);
    });
  });

  group('Hope ID 形状（插件按冒号切播放参数）', () {
    test('dramaId 带源前缀、剥前缀往返、已带前缀不叠加', () {
      expect(HopeContentClient.hopeDramaId('fourkvm', 'abc'), 'fourkvm:abc');
      expect(
        HopeContentClient.hopeDramaId('fourkvm', 'fourkvm:abc'),
        'fourkvm:abc',
      );
      // sourceId 自带冒号（type:id）原样保留在前缀之后。
      expect(
        HopeContentClient.hopeDramaId('ai2048', 'movie:9'),
        'ai2048:movie:9',
      );
      expect(HopeContentClient.hopeSourceId('fourkvm', 'fourkvm:abc'), 'abc');
      expect(HopeContentClient.hopeSourceId('fourkvm', 'abc'), 'abc');
    });

    test('buildHopeTask：4k影视 chapterKey 切出 dataid_secretKey', () {
      // detail 章节 id 经垫片 chapterId 生成 `源:sourceId:key`；
      // 插件 chapterKey 取 lastIndexOf(':') 之后再按 '_' 切。
      final task = HopeContentClient.buildHopeTask('fourkvm', 'series1', {
        'id': 'fourkvm:series1:12345_secretABC',
        'pageUrl': 'https://www.4kvm.net/play/secretABC',
        'currentEpisode': 1,
      });
      expect(task['dramaId'], 'fourkvm:series1');
      expect(task['chapterId'], 'fourkvm:series1:12345_secretABC');
      expect(task['index'], 1);
      final drama = task['drama'] as Map;
      expect(drama['id'], 'fourkvm:series1');
      expect(drama['sourceId'], 'series1');
      expect(drama['source'], 'fourkvm');
      final chapterId = (task['chapter'] as Map)['id'] as String;
      final key = chapterId.substring(chapterId.lastIndexOf(':') + 1);
      expect(key, '12345_secretABC');
    });

    test('旧存量章节 id（| 拼接）迁移成冒号形状', () {
      final task = HopeContentClient.buildHopeTask('fourkvm', 'series1', {
        'id': 'series1|12345_secretABC',
        'currentEpisode': 2,
      });
      expect((task['chapter'] as Map)['id'], 'fourkvm:series1:12345_secretABC');
      expect(task['chapterId'], 'fourkvm:series1:12345_secretABC');
    });

    test('垫片 dramaId/chapterId 生成冒号形状', () {
      final bundle = parseHopeBundles(hopeZip()).single;
      final script = buildHopeDriverScript(
        bundle: bundle,
        op: 'categories',
        args: const [],
        state: const {},
      );
      expect(script, contains("__hopeSource + ':' + id"));
      expect(script, contains("parts.join(':')"));
      expect(script, isNot(contains("parts.join('|')")));
    });
  });

  group('Hope 伪分类归一（市场短剧全打不开）', () {
    test('catalog 收到 all 换首个真实分类，真有 all 的站保留', () {
      const cats = [
        DramaSiteCategory('recommend', '推荐'),
        DramaSiteCategory('new', '最新'),
      ];
      expect(
        HopeContentClient.resolveHopeCatalogCategoryId('all', cats),
        'recommend',
      );
      expect(
        HopeContentClient.resolveHopeCatalogCategoryId('', cats),
        'recommend',
      );
      expect(
        HopeContentClient.resolveHopeCatalogCategoryId('new', cats),
        'new',
      );
      const withAll = [
        DramaSiteCategory('all', '全部'),
        DramaSiteCategory('new', '最新'),
      ];
      expect(
        HopeContentClient.resolveHopeCatalogCategoryId('all', withAll),
        'all',
      );
    });
  });

  test('DramaPlaySource 形状 sanity', () {
    const source = DramaPlaySource(url: 'https://example.com/a.m3u8');
    expect(source.variants, isEmpty);
  });
}
