// 云6口令导入→打开链（2026-12-30 用户发 3 条口令报「导入好像没有
// 链接上」「站点打不开」定根批）：
//
// - 3 条真口令（无 @密码）格式识别：剪贴板扫出 3 条、取回地址逐字对；
//   解码端点真网实测三条均 return_code 0，载荷是 home_rule_v2 +
//   base64://@标题@<规则 JSON>，本文件用同形态合成载荷回放（不嵌
//   真规则代码），批量导入链须走仓库注入的同一 http client 取回；
// - 打开链：规则首页轮播卡无 try 调 writeFile/getPath/setPageTitle，
//   垫片此前缺文件族函数，整页抛错只剩「加载失败」。组装脚本丢进
//   node 真跑，断言卡片出得来且文件族往返语义对。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:fqapp/hiker/haikuo_clipboard.dart';
import 'package:fqapp/hiker/haikuo_codec.dart';
import 'package:fqapp/hiker/haikuo_js_prelude.dart';
import 'package:fqapp/hiker/haikuo_store.dart';
import 'package:fqapp/hiker/hiker_sites.dart';

const _codes = <String, String>{
  'qtd1ava6v7d5eww7': 'FullEroticMovies',
  'yu2pdne0lozsgqpe': 'V1百色',
  'kgenlqu4qow8fwbd': '多啪视频',
};

/// 与真载荷同形态的合成规则：pages 子页模块首页先 writeFile 写轮播
/// HTML 卡（无 try，与真规则 localCard 同写法），再 setResult 卡片。
String _syntheticCodeText(String title) {
  final rule = {
    'title': title,
    'author': '测试',
    'version': 20261230,
    'url': 'hiker://empty##fypage',
    'col_type': 'movie_3',
    'type': 'video',
    'group': '18+',
    'find_rule':
        "js:var d=[];try{\$.require('hiker://page/eng').home(d);}"
        "catch(e){d.push({title:'加载失败，下拉刷新再试',"
        "col_type:'text_center_1'});}setResult(d);",
    'pages': jsonEncode([
      {
        'col_type': 'movie_3',
        'name': '引擎',
        'path': 'eng',
        'rule':
            "js:var ENG={home:function(d){"
            "setPageTitle('$title');"
            "var file='hiker://files/_cache/head.html';"
            "writeFile(file,'<html><body>轮播</body></html>');"
            "d.push({url:getPath(file),desc:'186&&list',"
            "col_type:'x5_webview_single'});"
            "d.push({title:'片一',pic:'https://img.example.com/1.jpg',"
            "url:'hiker://page/detail?id=1',col_type:'movie_3'});"
            "}};\$.exports=ENG;",
      },
    ]),
  };
  final payload = base64Encode(utf8.encode(jsonEncode(rule)));
  return '海阔视界规则分享，当前分享的是：小程序￥home_rule_v2￥'
      'base64://@$title@$payload';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('3 条真云6口令（无密码）：剪贴板识别 3 条，取回地址逐字对', () {
    final text = _codes.keys.map((c) => '云6oooole/xxxxxx/$c').join('\n');
    final candidates = HaikuoClipboardScan.extract(text);
    expect(candidates, hasLength(3));
    for (final entry in _codes.entries) {
      expect(
        HaikuoCodec.cloudApiUrl('云6oooole/xxxxxx/${entry.key}'),
        'https://pasteme.tyrantg.com/api/getContent/${entry.key}',
      );
    }
  });

  test('批量导入：云取回走仓库同一 client，3 条落库进扩展区', () async {
    final rootDir = Directory.systemTemp.createTempSync('cloud6_import');
    addTearDown(() => rootDir.deleteSync(recursive: true));
    final fetched = <String>[];
    final client = MockClient((request) async {
      final code = request.url.pathSegments.last;
      fetched.add(code);
      final title = _codes[code];
      if (title == null) return http.Response('{}', 404);
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({'return_code': 0, 'data': _syntheticCodeText(title)}),
        ),
        200,
      );
    });
    final store = HaikuoStore(rootOverride: rootDir, httpClient: client);
    final text = _codes.keys.map((c) => '云6oooole/xxxxxx/$c').join('\n');
    final report = await importHaikuoCandidates(
      store,
      HaikuoClipboardScan.extract(text),
      origin: '口令',
    );
    expect(report.failures, isEmpty, reason: report.summaryText);
    expect(report.importedTotal, 3);
    expect(fetched, _codes.keys.toList());
    final stored = await store.list();
    expect(
      stored.map((p) => p.name).toSet(),
      _codes.values.toSet(),
    );
    final entries = await hikerPluginZoneEntries(store: store);
    for (final title in _codes.values) {
      expect(entries.any((e) => e.name == title), isTrue, reason: title);
    }
  });

  test('打开链：组装脚本 node 真跑，writeFile 首页卡片出得来', () {
    final script = buildHaikuoEvalScript(
      cryptoFactorySource: '',
      vars: const {},
      myUrl: 'hiker://empty##1',
      page: 1,
      cls: '',
      rule: const {'title': 'V1百色'},
      mainScript:
          "var d=[];try{\$.require('hiker://page/eng').home(d);}"
          "catch(e){d.push({title:'加载失败，下拉刷新再试',"
          "col_type:'text_center_1'});}setResult(d);",
      pages: {
        'eng':
            "js:var ENG={home:function(d){"
            "setPageTitle('V1百色');"
            "var file='hiker://files/_cache/head.html';"
            "writeFile(file,'<html><body>轮播</body></html>');"
            "d.push({url:getPath(file),desc:'186&&list',"
            "col_type:'x5_webview_single'});"
            "d.push({title:'片一',pic:'https://img.example.com/1.jpg',"
            "url:'hiker://page/detail?id=1',col_type:'movie_3'});"
            "}};\$.exports=ENG;",
      },
    );
    const shim = '''
let __result = null;
globalThis.setResult = (v) => { __result = v; };
globalThis.fetch = () => '';
globalThis.request = () => '';
globalThis.pdfa = () => '[]';
globalThis.pdfh = () => '';
globalThis.pd = () => '';
''';
    const tail = '''
const items = (__result && __result.items) || [];
const out = {
  titles: items.map((i) => i.title || ''),
  cols: items.map((i) => i.col_type || ''),
  x5url: (items.find((i) => i.col_type === 'x5_webview_single') || {}).url || '',
  readBack: readFile('hiker://files/_cache/head.html'),
  exist: fileExist('hiker://files/_cache/head.html'),
  pageTitle: getPageTitle(),
  deleted: deleteFile('hiker://files/_cache/head.html'),
  afterDelete: readFile('hiker://files/_cache/head.html'),
};
process.stdout.write(JSON.stringify(out));
''';
    final dir = Directory.systemTemp.createTempSync('cloud6_open_');
    addTearDown(() => dir.deleteSync(recursive: true));
    // QuickJS 顶层 var 落全局，$.require 的间接 eval 看得到 $；
    // node 模块作用域里 var 不落全局，须经 vm 全局运行同语义。
    final file = File('${dir.path}/run.js')
      ..writeAsStringSync(
        '$shim\nrequire("vm").runInThisContext('
        '${jsonEncode(script)});\n$tail',
      );
    final result = Process.runSync('node', [file.path]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    final out = Map<String, dynamic>.from(
      jsonDecode(result.stdout as String) as Map,
    );
    expect(out['titles'], contains('片一'));
    expect(out['titles'], isNot(contains('加载失败，下拉刷新再试')));
    expect(out['x5url'], startsWith('data:text/html;charset=utf-8,'));
    expect(out['readBack'], '<html><body>轮播</body></html>');
    expect(out['exist'], isTrue);
    expect(out['pageTitle'], 'V1百色');
    expect(out['deleted'], isTrue);
    expect(out['afterDelete'], '');
  });
}
