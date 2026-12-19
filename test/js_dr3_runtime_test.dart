import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/drama_site_content.dart';
import 'package:fqapp/services/engine_site_content.dart';
import 'package:fqapp/services/js_dr3_runtime.dart';
import 'package:fqapp/services/js_spider_package.dart';

/// dr3 / drpy3 单站 JS 源适配（2026-12-19 用户发「三站合一短剧」
/// 问能播放这种源吗）：旧驱动不认 export default、不传 ctx，
/// 这类源此前整站打不开。
void main() {
  const dr3Source = '''
/*
@header({
title: '三站合一短剧',
lang: 'dr3',
searchable: 1, filterable: 0, quickSearch: 0,
})
*/
const UA = 'test';
export default {
  meta: { title: '三站合一短剧', host: 'https://example.com', searchable: 1 },
  async init(ctx, ext) { this.proxyBase = await ctx.getProxyUrl(); },
  async home(ctx, filter) {
    return { class: [{ type_id: 'hg:hg-2', type_name: '黄果·都市爱情' }] };
  },
  async homeVod(ctx) { return { list: [] }; },
  async category(ctx, tid, pg, filter, extend) {
    const res = await ctx.req('https://example.com/list', { headers: {} });
    return { page: pg, pagecount: 1, list: [] };
  },
  async detail(ctx, id, fullId) { return { list: [] }; },
  async play(ctx, flag, id, flags) {
    return { parse: 0, jx: 0, url: 'https://example.com/a.m3u8', header: {} };
  },
  async search(ctx, wd, quick, pg) { return { list: [] }; },
  async proxy(ctx, params) {
    return [200, 'image/jpeg', 'aGVsbG8=', { 'Content-Type': 'image/jpeg' }, 1];
  },
  async _proxy(ctx) { return this.proxyBase || ''; },
};
''';

  test('形态识别：@header lang dr3 认得出，站名取自报标题', () {
    final pkg = analyzeJsSpider(dr3Source);
    expect(pkg.form, JsSpiderForm.dr3);
    expect(pkg.formLabel, 'dr3 JS 源');
    expect(pkg.title, '三站合一短剧');
    expect(pkg.runtimeNote, isEmpty);
    expect(looksLikeDr3SpiderSource(dr3Source), isTrue);
  });

  test('形态识别：无 @header 时 export default + ctx 三件套也认', () {
    const source = '''
export default {
  meta: { title: '某短剧', host: 'https://example.com' },
  async home(ctx) { return { class: [] }; },
  async category(ctx, tid, pg) {
    await ctx.req('https://example.com/');
    return { list: [] };
  },
};
''';
    expect(analyzeJsSpider(source).form, JsSpiderForm.dr3);
    expect(analyzeJsSpider(source).title, '某短剧');
  });

  test('形态识别：idj 插件 export default + host 不误认 dr3', () {
    const idj = '''
export default {
  async home(args) { return host.fetch({ url: 'https://example.com/' }); },
  async category(args) { return { list: [] }; },
};
''';
    expect(looksLikeDr3SpiderSource(idj), isFalse);
    expect(analyzeJsSpider(idj).form, isNot(JsSpiderForm.dr3));
  });

  test('驱动脚本：export default 改写、ctx 注入、this 绑定、proxy 元组归一', () {
    final driver = buildDr3DriverScript(
      script: dr3Source,
      operation: 'category',
      tid: 'hg:hg-2',
      page: 2,
      proxyBase: 'proxy://do=js&siteKey=imp1',
    );
    expect(driver, isNot(contains('\nexport default {')));
    expect(driver, contains('var __dr3_spider ='));
    expect(driver, contains('__hopeEnvelope'));
    expect(driver, contains('getProxyUrl'));
    expect(driver, contains('proxy://do=js&siteKey=imp1'));
    expect(driver, contains('spider.init.call(spider, ctx'));
    expect(driver, contains('fn.call(spider, ctx, __args.tid, __args.page'));
    expect(driver, contains('bodyBase64'));
    expect(driver, contains('batchFetch'));
  });

  test('驱动脚本：proxy 操作传查询参数，play 传 flag/id', () {
    final proxyDriver = buildDr3DriverScript(
      script: dr3Source,
      operation: 'proxy',
      params: {
        'do': 'js',
        'siteKey': 'imp1',
        'do2': 'pic',
        'url': 'https://x/y.jpg',
      },
    );
    expect(proxyDriver, contains('"do2":"pic"'));
    expect(proxyDriver, contains('fn.call(spider, ctx, __args.params)'));

    final playDriver = buildDr3DriverScript(
      script: dr3Source,
      operation: 'play',
      flag: '黄果',
      playId: 'hg@@28@@1',
    );
    expect(
      playDriver,
      contains('fn.call(spider, ctx, __args.flag, __args.playId'),
    );
  });

  test('驱动脚本：未知动作抛错', () {
    expect(
      () => buildDr3DriverScript(script: dr3Source, operation: 'bogus'),
      throwsArgumentError,
    );
  });

  test('旧存量记录：登记形态是 classic 也按源码认 dr3 并实现 localProxy', () {
    final client = JsSiteContentClient(
      dr3Source,
      form: JsSpiderForm.classic,
      registryId: 'imp1',
    );
    expect(client, isA<LocalProxyCapable>());
  });

  test('proxy 元组回包形状与 parseLocalProxyResponse 对齐', () {
    final response = parseLocalProxyResponse({
      'status': 200,
      'mime': 'image/jpeg',
      'bodyBase64': 'aGVsbG8=',
      'headers': {'Content-Type': 'image/jpeg'},
    });
    expect(response.status, 200);
    expect(response.mime, 'image/jpeg');
    expect(String.fromCharCodes(response.body), 'hello');
  });
}
