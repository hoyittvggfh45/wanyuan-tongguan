import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:fqapp/services/builtin_shun_audio.dart';
import 'package:fqapp/services/builtin_site_modules.dart';
import 'package:fqapp/services/js_shun_runtime.dart';
import 'package:fqapp/services/js_spider_package.dart';
import 'package:fqapp/services/source_registry.dart';

List<int> _zip(Map<String, String> files) {
  final archive = Archive();
  files.forEach((name, content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  });
  return ZipEncoder().encode(archive);
}

const _script = '''
registerSource({id:'s1',name:'测试听书',group:'听书',
 categoryMenus:function(){return [{title:'分类',tabs:[{title:'推荐',url:'https://x.test/list'}]}]},
 categoryPage:function(url){return {books:[{bookUrl:'https://x.test/b1',title:'书'}]}},
 search:function(k,p){return {books:[]}},
 bookDetail:function(url){return {title:'书',episodes:[{title:'第一集',url:'https://x.test/a.mp3'}]}},
 audio:function(url){return url;}
});
''';

void main() {
  test('听书插件包 zip 解析与静态源抽取', () {
    final bytes = _zip({
      'manifest.json': jsonEncode({
        'name': 'ShunSources',
        'version': '5.7',
        'scripts': ['common.js', 'sites.js'],
      }),
      'common.js': 'var Shun = {};',
      'sites.js': _script,
    });
    expect(looksLikeShunBundle(bytes), isTrue);
    final bundle = parseShunBundle(bytes)!;
    expect(bundle.name, 'ShunSources');
    expect(bundle.version, '5.7');
    expect(bundle.script, contains('registerSource'));
    final sources = extractShunSourcesStatic(bundle.script);
    expect(sources.single.name, '测试听书');
    expect(sources.single.group, '听书');
  });

  test('非插件包 zip 不认', () {
    final bytes = _zip({'a.txt': 'hello'});
    expect(looksLikeShunBundle(bytes), isFalse);
    expect(parseShunBundle(bytes), isNull);
  });

  test('形态识别与驱动含 host 垫片', () {
    expect(analyzeJsSpider(_script).form, JsSpiderForm.shunAudio);
    expect(looksLikeShunScript(_script), isTrue);
    final driver = buildShunDriverScript(
      script: _script,
      operation: 'detail',
      sourceId: 's1',
      vodId: 'https://x.test/b1',
    );
    expect(driver, contains('__shunHost'));
    expect(driver, contains('registerSource'));
    expect(driver, contains('createCheerio'));
  });

  test('远程 zip 直链分类为听书插件包', () {
    expect(
      classifyBookSourceInput(
        'https://gitee.com/whykan/ssxz/raw/master/Sources-v5.7.zip',
      ),
      BookSourceImportKind.remoteShunZip,
    );
    expect(
      classifyBookSourceInput('https://x.test/book.json'),
      BookSourceImportKind.remote,
    );
  });

  test('听书包内置两包解包哈希与常驻口径', () {
    final bundles = builtinShunAudioBundles();
    expect(bundles.length, 2);
    for (final item in bundles) {
      expect(sha256.convert(item.bytes).toString(), item.sha256);
      final bundle = parseShunBundle(item.bytes);
      expect(bundle, isNotNull, reason: item.bundleId);
      expect(bundle!.script, contains('registerSource'));
    }
    expect(
      BuiltinSiteModules.isResidentCoreSite('builtin_shun_sources_x'),
      isTrue,
    );
    expect(
      BuiltinSiteModules.isResidentCoreSite('builtin_shun_ebook_y'),
      isTrue,
    );
  });
}
