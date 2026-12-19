import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/builtin_dr3_sanzhanheyi.dart';
import 'package:fqapp/services/builtin_site_modules.dart';
import 'package:fqapp/services/drama_sites.dart';
import 'package:fqapp/services/js_spider_package.dart';
import 'package:fqapp/services/source_registry.dart';

/// 三站合一短剧 dr3 源内置（2026-12-19 用户令「三合一js你
/// 没有内置啊」）：此前只适配导入播放，不导入短剧区没这个站。
void main() {
  test('内嵌源码完整：sha256 对账、dr3 形态与自报站名认得出', () {
    final source = builtinDr3SanzhanheyiSource();
    expect(
      sha256.convert(utf8.encode(source)).toString(),
      builtinDr3SanzhanheyiSha256,
    );
    final pkg = analyzeJsSpider(source);
    expect(pkg.form, JsSpiderForm.dr3);
    expect(pkg.title, builtinDr3SanzhanheyiName);
    expect(source, contains('export default'));
  });

  test('内置站归短剧区且常驻不可卸载', () {
    expect(
      isShortDramaSite(builtinDr3SanzhanheyiId, builtinDr3SanzhanheyiName),
      isTrue,
    );
    expect(
      BuiltinSiteModules.isResidentCoreSite(builtinDr3SanzhanheyiId),
      isTrue,
    );
  });

  test('登记行口径：内置区 jsImport + dr3 + 成人门控标记', () {
    final entry = SourceEntry(
      id: builtinDr3SanzhanheyiId,
      name: builtinDr3SanzhanheyiName,
      kind: SourceKind.jsImport,
      address: '$builtinDr3SanzhanheyiId.js',
      detail: 'dr3 JS 源 · 内置',
      extra: const {
        'path': '/tmp/builtin_dr3_sanzhanheyi.js',
        'contentType': 'video',
        'jsForm': 'dr3',
        'builtin': true,
        'siteZone': 'builtin',
        'isAdult': true,
        'shortDrama': true,
      },
    );
    expect(siteZoneOfEntry(entry), 'builtin');
    expect(siteDisplayZoneOfEntry(entry), 'builtin');
    expect(SourceRegistry.entryCanBuildClient(entry), isTrue);
  });
}
