import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/js_dr_rule_runtime.dart';
import 'package:fqapp/services/js_spider_package.dart';

const _dsSource = '''
/*
@header({
  searchable: 2,
  title: 'GetAV[ds]',
  lang: 'ds'
})
*/
var rule = {
  title: 'GetAV[ds]',
  host: 'https://example.com',
  homeUrl: '/zh',
  url: '/zh/fyclass/fypage',
  searchUrl: '/zh/search?q=**',
  detailUrl: '/zh/videos/fyid',
  class_name: '最新&热门',
  class_url: 'latest&hot',
  推荐: async function () { return []; },
  一级: async function () { return []; },
  二级: async function () { return {}; },
  搜索: async function () { return []; },
  lazy: async function () { return {parse: 0, url: this.input}; }
};
''';

void main() {
  test('ds 规则形态识别：lang 声明与 var rule 字段', () {
    expect(isDrRuleScript(_dsSource), isTrue);
    expect(isDrRuleScript("var rule={lang:'dr2',host:'https://e'}"), isTrue);
    expect(
      isDrRuleScript('var rule={host:"https://e",class_name:"a",一级:"*"}'),
      isTrue,
    );
    expect(isDrRuleScript('function categoryContent(){}'), isFalse);
    expect(isDrRuleScript('export default {meta:{title:"x"}}'), isFalse);
  });

  test('静态分析：drRule 形态有引擎不再报坏站、站名取 header', () {
    final pkg = analyzeJsSpider(_dsSource);
    expect(pkg.form, JsSpiderForm.drRule);
    expect(pkg.runtimeNote, isEmpty);
    expect(pkg.title, 'GetAV[ds]');
  });

  test('驱动脚本：规则字段桥接全链动作', () {
    for (final op in [
      'home',
      'homeVod',
      'category',
      'detail',
      'search',
      'play',
    ]) {
      final driver = buildDrRuleDriverScript(
        script: _dsSource,
        operation: op,
        tid: 'latest',
        page: 2,
        query: 'abc',
        vodId: 'bf-585',
        playId: 'https://example.com/v.m3u8',
      );
      expect(driver, contains("var op = '$op'"), reason: op);
      expect(driver, contains('class_name'), reason: op);
      expect(driver, contains('__listOp'), reason: op);
      expect(driver, contains('G.request'), reason: op);
      expect(driver, isNot(contains('__DR_OP__')), reason: op);
      expect(driver, isNot(contains('__DR_ARGS__')), reason: op);
    }
    final category = buildDrRuleDriverScript(
      script: _dsSource,
      operation: 'category',
      tid: 'latest',
      page: 2,
    );
    expect(category, contains('"tid":"latest"'));
    expect(category, contains('"page":2'));
  });

  test('dr2 \$js.toString 定义期可用：前置在源脚本之前、request 同步', () {
    const dr2Source = '''
/* @header({title:'GetAV[dr2]', lang:'dr2'}) */
var rule = {
  title: 'GetAV[dr2]', host: 'https://example.com',
  class_name: '最新', class_url: 'latest',
  一级: \$js.toString(() => { setResult([]); }),
  lazy: \$js.toString(() => { input = {parse: 0, url: input}; })
};
''';
    expect(isDrRuleScript(dr2Source), isTrue);
    final driver = buildDrRuleDriverScript(
      script: dr2Source,
      operation: 'category',
      tid: 'latest',
    );
    // $js 前置必须排在源脚本的 rule 定义之前（真机定根）。
    expect(driver.indexOf('var \$js'), lessThan(driver.indexOf('var rule')));
    expect(driver, contains("return 'js:'"));
    // dr2 同步用 request，宿主不包 Promise。
    expect(driver, contains('G.request = function'));
    expect(driver, isNot(contains('G.request = async function')));
    // setResult/VOD/input 改写回结果捕获在。
    expect(driver, contains('__withCapture'));
    expect(driver, contains('return input;'));
  });

  test('驱动脚本：未知动作抛错', () {
    expect(
      () => buildDrRuleDriverScript(script: _dsSource, operation: 'bogus'),
      throwsArgumentError,
    );
  });
}
