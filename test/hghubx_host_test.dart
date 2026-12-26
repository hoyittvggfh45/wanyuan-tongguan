// HGhubX 真运行（海阔三期）：宿主垫片之上的站点客户端五面
// （分类/目录/搜索/详情/播放）、能力探针、manifest 解析、
// 工厂接线。全部注入假执行器（按组装脚本里的 ex["op"] 判别
// 调用面、回放罐头信封），不真连网、不碰真 QuickJS 桥；
// 垫片＋真样本 code 的端到端验证走 Node 验证台（见报告）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/hiker/haikuo_codec.dart';
import 'package:fqapp/hiker/haikuo_program.dart';
import 'package:fqapp/hiker/haikuo_site_client.dart';
import 'package:fqapp/hiker/haikuo_store.dart';
import 'package:fqapp/hiker/hghubx_site_client.dart';
import 'package:fqapp/hiker/hiker_sites.dart';

String _fixtureJson() =>
    File('test/fixtures/hiker_hghubx_huangguo.json').readAsStringSync();

HaikuoProgram _fixtureProgram() =>
    HaikuoCodec.parseText(_fixtureJson()).single;

/// 罐头执行器：按 op 回信封，并记录每次调用的 op 与 input。
class _FakeEval {
  final List<String> ops = [];
  final List<Map<String, dynamic>> inputs = [];
  final Map<String, dynamic> results = {};
  final Set<String> noMethod = {};
  Map<String, dynamic> storageToReturn = {};

  Future<dynamic> call(String script, {int timeoutMs = 30000}) async {
    final opMatch = RegExp(r'ex\["(\w+)"\]').firstMatch(script);
    final op = opMatch?.group(1) ?? '';
    ops.add(op);
    final inputMatch = RegExp(r'fn\((\{.*?\}), host\)').firstMatch(script);
    inputs.add(
      inputMatch == null
          ? <String, dynamic>{}
          : jsonDecode(inputMatch.group(1)!) as Map<String, dynamic>,
    );
    if (noMethod.contains(op)) {
      return {
        '__hgEnvelope': 1,
        'ok': false,
        'errorCode': 'NO_METHOD',
        'error': '规则没有实现该方法',
        'storage': storageToReturn,
      };
    }
    return {
      '__hgEnvelope': 1,
      'ok': true,
      'result': results[op],
      'storage': storageToReturn,
    };
  }
}

Map<String, dynamic> _card(int id, String title, {bool finished = false}) => {
  'id': id,
  'title': title,
  'cover': 'https://img.example.com/c$id.jpg',
  'description': '简介$id',
  'episode_count': 12,
  'total_episodes': 12,
  'is_finished': finished,
  'score': 8.0,
  'author': {'id': 7, 'name': '作者甲', 'avatar': ''},
};

_FakeEval _stockedEval() {
  final fake = _FakeEval();
  fake.results['init'] = {'ok': true, 'base': 'https://mirror.example.com'};
  fake.results['tags'] = {
    'categories': [
      {
        'code': 'movie',
        'name': '电影',
        'tags': [
          {'id': 1, 'name': '动作', 'slug': '动作'},
          {'id': 2, 'name': '爱情', 'slug': '爱情'},
        ],
      },
      {
        'code': 'tv',
        'name': '剧集',
        'tags': [
          {'id': 3, 'name': '国产剧', 'slug': '国产剧'},
        ],
      },
    ],
  };
  fake.results['home'] = {
    'items': [_card(1, '狂龙出山'), _card(2, '凤归九霄', finished: true)],
    'pagination': {'page': 1, 'pages': 3, 'size': 20, 'total': 50},
  };
  fake.results['category'] = {
    'items': [_card(3, '分类片')],
    'pagination': {'page': 1, 'pages': 1, 'size': 20, 'total': 1},
  };
  fake.results['search'] = {
    'items': [_card(1, '狂龙出山')],
    'pagination': {'page': 1, 'pages': 1, 'size': 20, 'total': 1},
    'keyword': '狂龙',
  };
  fake.results['detail'] = {
    'id': 123,
    'title': '狂龙出山',
    'description': '这是一部短剧',
    'cover': 'https://img.example.com/big.jpg',
    'tags': ['动作', '逆袭'],
    'score': 8.5,
    'episode_count': 2,
    'episodes': [
      {'ep_num': 1, 'title': '第1集', 'duration': 90, 'status': 1},
      {'ep_num': 2, 'title': '第2集', 'duration': 95, 'status': 1},
    ],
    'author': {'id': 7, 'name': '作者甲', 'avatar': ''},
    'video_url': '',
  };
  fake.results['playback'] = {
    'id': '123',
    'ep': 2,
    'title': '第2集',
    'video_url': 'https://cdn.example.com/v.m3u8',
    'video_url_hevc': 'https://cdn.example.com/v_hevc.m3u8',
    'streams': {
      'main': 'https://cdn.example.com/v.m3u8',
      'hevc': 'https://cdn.example.com/v_hevc.m3u8',
    },
  };
  return fake;
}

HghubxSiteContentClient _client(_FakeEval fake, {HaikuoVarsStore? store}) {
  final program = _fixtureProgram();
  return HghubxSiteContentClient(
    program: program,
    manifest: HghubxManifest.tryParse(program)!,
    evalFn: fake.call,
    varsStore: store ?? HaikuoVarsStore(),
  );
}

void main() {
  group('探针与 manifest（真样本）', () {
    test('黄果短剧真样本：入列、探针放行、manifest 字段对位', () {
      final program = _fixtureProgram();
      expect(program.ruleType, 'hghubX');
      expect(program.name, '黄果短剧');
      expect(hghubxShellBlockReason(program), isNull);

      final manifest = HghubxManifest.tryParse(program);
      expect(manifest, isNotNull);
      expect(manifest!.id, 'com.hghubx.huangguo.official');
      expect(manifest.version, '1.2.1');
      expect(manifest.hasHome, isTrue);
      expect(manifest.hasSearch, isTrue);
      expect(manifest.hasCatalog, isTrue);
      expect(manifest.hasDetail, isTrue);
      expect(manifest.hasPlayback, isTrue);
      // 图片解密声明解析保留（壳图片通道暂无扩展点，见报告）。
      expect(manifest.imageDecrypt['algorithm'], 'aes-128-cbc');
      expect(manifest.imageDecrypt['key'], isNotEmpty);
    });

    test('没有任何影视能力的 HGhubX：探针给中文原因、不判死', () {
      final text = jsonEncode({
        'manifest': {
          'name': '纯工具规则',
          'version': '1.0.0',
          'capabilities': {'posts': true},
        },
        'code': 'module.exports = { posts: function () { return {}; } };',
      });
      final program = HaikuoCodec.parseText(text).single;
      expect(program.ruleType, 'hghubX');
      expect(hghubxShellBlockReason(program), contains('没有影视浏览能力'));
    });
  });

  group('工厂接线', () {
    test('按站点 id 建出 HGhubX 客户端（与经典规则同一出口）', () async {
      final rootDir = await Directory.systemTemp.createTemp('hghubx_store');
      addTearDown(() => rootDir.delete(recursive: true));
      final store = HaikuoStore(rootOverride: rootDir);
      final program = _fixtureProgram();
      await store.addAll([program]);
      final fake = _stockedEval();
      final client = await haikuoClientForSiteId(
        hikerSiteIdOf(program),
        store: store,
        evalFn: fake.call,
      );
      expect(client, isA<HghubxSiteContentClient>());
    });
  });

  group('客户端五面（假执行器回放）', () {
    test('分类：tags 分组与标签两级铺平、带父级与路径', () async {
      final client = _client(_stockedEval());
      final categories = await client.categories();
      expect(categories.map((c) => c.id), [
        'all',
        'cate:movie',
        'tag:动作',
        'tag:爱情',
        'cate:tv',
        'tag:国产剧',
      ]);
      final action = categories.firstWhere((c) => c.id == 'tag:动作');
      expect(action.parentId, 'cate:movie');
      expect(action.displayName, '电影/动作');
    });

    test('目录：all 走 home、分页 hasMore 按 pagination.pages', () async {
      final fake = _stockedEval();
      final client = _client(fake);
      final page1 = await client.catalog('all', 1);
      expect(page1.items.map((i) => i.title), ['狂龙出山', '凤归九霄']);
      expect(page1.items.first.id, '1');
      expect(page1.items.first.remark, '更新至12集');
      expect(page1.items.last.remark, '全12集');
      expect(page1.hasMore, isTrue);
      // init 只在首次调用前跑一次。
      expect(fake.ops.where((op) => op == 'init').length, 1);
      expect(fake.ops, contains('home'));
    });

    test('目录：标签分类走 category、cate 传标签 slug', () async {
      final fake = _stockedEval();
      final client = _client(fake);
      final page = await client.catalog('tag:动作', 1);
      expect(page.items.single.title, '分类片');
      expect(page.hasMore, isFalse);
      final idx = fake.ops.indexOf('category');
      expect(fake.inputs[idx]['cate'], '动作');
    });

    test('搜索：走 search 方法、q 透传', () async {
      final fake = _stockedEval();
      final client = _client(fake);
      final items = await client.search('狂龙');
      expect(items.single.title, '狂龙出山');
      final idx = fake.ops.indexOf('search');
      expect(fake.inputs[idx]['q'], '狂龙');
    });

    test('搜索：规则没实现 search 时按接口约定回空', () async {
      final fake = _stockedEval();
      fake.noMethod.add('search');
      final client = _client(fake);
      expect(await client.search('狂龙'), isEmpty);
    });

    test('详情：选集/简介/标签/作者映射，videoId 带集号', () async {
      final client = _client(_stockedEval());
      final detail = await client.detail('123');
      expect(detail.title, '狂龙出山');
      expect(detail.synopsis, '这是一部短剧');
      expect(detail.cover, 'https://img.example.com/big.jpg');
      expect(detail.episodes.map((e) => e.videoId), ['123|1', '123|2']);
      expect(detail.episodes.last.title, '第2集');
      expect(detail.extra['tags'], '动作 逆袭');
      expect(detail.extra['author'], '作者甲');
      expect(detail.extra['score'], '8.5');
    });

    test('详情：规则没实现 detail 时给中文原因', () async {
      final fake = _stockedEval();
      fake.noMethod.add('detail');
      final client = _client(fake);
      await expectLater(
        client.detail('123'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('没有详情能力'),
          ),
        ),
      );
    });

    test('播放：playback 主线＋HEVC 变体，id/ep 透传', () async {
      final fake = _stockedEval();
      final client = _client(fake);
      final detail = await client.detail('123');
      final source = await client.playSource(detail.episodes.last);
      expect(source.url, 'https://cdn.example.com/v.m3u8');
      expect(source.variants.single.name, 'HEVC');
      expect(source.variants.single.url, 'https://cdn.example.com/v_hevc.m3u8');
      final idx = fake.ops.indexOf('playback');
      expect(fake.inputs[idx]['id'], 123);
      expect(fake.inputs[idx]['ep'], 2);
    });

    test('存储回写：信封 storage 落进变量仓、下次调用带上', () async {
      final fake = _stockedEval();
      fake.storageToReturn = {'linecur': '{"base":"https://m.example.com"}'};
      final varsStore = HaikuoVarsStore();
      final client = _client(fake, store: varsStore);
      await client.catalog('all', 1);
      final vars = await varsStore.read();
      expect(vars['linecur'], '{"base":"https://m.example.com"}');
    });

    test('执行失败：规则报错只给通用中文、原文不进异常', () async {
      Future<dynamic> failing(String script, {int timeoutMs = 30000}) async {
        return {
          '__hgEnvelope': 1,
          'ok': false,
          'errorCode': 'RULE_ERROR',
          'error': 'TypeError: something english',
          'storage': <String, dynamic>{},
        };
      }

      final program = _fixtureProgram();
      final client = HghubxSiteContentClient(
        program: program,
        manifest: HghubxManifest.tryParse(program)!,
        evalFn: failing,
        varsStore: HaikuoVarsStore(),
      );
      await expectLater(
        client.catalog('all', 1),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            '规则执行失败，请稍后重试',
          ),
        ),
      );
    });
  });
}
