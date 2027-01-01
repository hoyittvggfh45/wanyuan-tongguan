import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/hot_update.dart';

void main() {
  group('补丁交付链（鸿蒙群2026-12-24截图反馈）', () {
    test('jsDelivr 清单/信号加5分钟桶cache-buster绕边缘旧缓存', () {
      // 实测 raw 已补丁78、jsDelivr 还停补丁73，raw 不通的
      // 用户吃不到市场去重/端口/唱KTV dex 修复。
      final now = DateTime.fromMillisecondsSinceEpoch(1798100000000);
      final bucket = 1798100000000 ~/ (5 * 60 * 1000);
      expect(
        hotPatchCacheBustUrl(
          'https://cdn.jsdelivr.net/gh/x/y@main/hotpatch/latest.json',
          now,
        ),
        'https://cdn.jsdelivr.net/gh/x/y@main/hotpatch/latest.json?v=$bucket',
      );
      // 同桶内不变、下一桶才变，不打穿 CDN。
      expect(
        hotPatchCacheBustUrl(
          'https://cdn.jsdelivr.net/gh/x/y@main/hotpatch/manifest.json',
          now.add(const Duration(minutes: 1)),
        ),
        contains('?v=$bucket'),
      );
      // 其余镜像不加。
      expect(
        hotPatchCacheBustUrl(
          'https://raw.githubusercontent.com/x/y/main/hotpatch/latest.json',
          now,
        ),
        'https://raw.githubusercontent.com/x/y/main/hotpatch/latest.json',
      );
    });

    test('原生后台认范围+bundle落盘+jsDelivr绕缓存（在树）', () {
      final bg = File(
        'android/app/src/main/kotlin/com/hongmeng/fanqie/'
        'HotPatchBackground.kt',
      ).readAsStringSync();
      // 条目/信号 baseVersionCode 恒151，适用认 min/max 范围，
      // 不再认基线相等把152-154全跳过。
      expect(bg, contains('appliesToBase'));
      expect(bg, contains('minBaseVersionCode'));
      expect(bg, isNot(contains('optLong("baseVersionCode") != base')));
      // bundle 包解包逐件验哈希+继承未变件+installBundle，
      // 基线传已装基线，不再拿 zip 当单 libapp 落盘。
      expect(bg, contains('installBundleFromZip'));
      expect(bg, contains('HotPatchStore.installBundle'));
      expect(bg, contains('installedBase'));
      // jsDelivr 绕边缘旧缓存与 Dart 同口径。
      expect(bg, contains('cdn.jsdelivr.net'));
      expect(bg, contains('5L * 60L * 1000L'));
    });

    test('installBundle带dex落盘清dex-opt旧oat（在树）', () {
      final hot = File(
        'android/app/src/main/kotlin/com/hongmeng/fanqie/HotPatch.kt',
      ).readAsStringSync();
      expect(
        hot,
        contains('File(dir(context), "dex-opt").deleteRecursively()'),
      );
    });
  });
}
