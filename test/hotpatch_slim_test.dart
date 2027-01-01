import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/hot_asset_override.dart';
import 'package:fqapp/services/hot_update.dart';

void main() {
  group('补丁瘦身继承口径', () {
    test('前面补丁打进去的未变持久件继承、不重复合入', () {
      final carry = hotPatchCarryOverPaths(
        [
          'libapp.so',
          'native/libfqapi_core.so',
          'dex/classes.dex',
          'assets/modules/ktv.vpm',
          'assets/jars/pan.jar',
          'assets/assets/modules/ktv.vpm',
          'assets/assets/jars/pan.jar',
          'exec/juduoxing',
          'python/host.py',
        ],
        {'libapp.so', 'dex/classes.dex'},
      );
      // native 核心与资产继承；新包已带的 dex 不继承旧件；
      // 旧包资产双份归一单份；libapp/exec/python 不继承
      // （聚多星 exec 不借继承复活）。
      expect(carry, {
        'native/libfqapi_core.so': 'native/libfqapi_core.so',
        'assets/modules/ktv.vpm': 'assets/modules/ktv.vpm',
        'assets/jars/pan.jar': 'assets/jars/pan.jar',
      });
    });

    test('新包带新资产时旧资产不继承', () {
      final carry = hotPatchCarryOverPaths(
        ['assets/jars/pan.jar', 'assets/assets/jars/pan.jar'],
        {'libapp.so', 'assets/jars/pan.jar'},
      );
      expect(carry, isEmpty);
    });
  });

  test('压缩 bundle 壳侧 ZipDecoder 能解（旧包不压缩是浪费）', () {
    final payload = Uint8List.fromList(
      List<int>.generate(200000, (i) => i % 251),
    );
    final archive = Archive()
      ..addFile(ArchiveFile('libapp.so', payload.length, payload));
    final zipped = ZipEncoder().encode(archive);
    expect(zipped.length, lessThan(payload.length ~/ 4));
    final decoded = ZipDecoder().decodeBytes(zipped);
    expect(decoded.files.single.name, 'libapp.so');
    expect(decoded.files.single.content, payload);
  });

  group('资产覆盖层单份口径', () {
    test('assets 前缀剥掉、单份落盘可读、旧双份兜底', () async {
      final tmp = await Directory.systemTemp.createTemp('hot_asset_slim');
      addTearDown(() async {
        HotAssetOverride.dir = null;
        await tmp.delete(recursive: true);
      });
      final bundle = Directory('${tmp.path}/bundle-66');
      HotAssetOverride.register(bundle.path);
      expect(
        HotAssetOverride.fileFor('assets/jars/pan.jar')!.path,
        '${bundle.path}/assets/jars/pan.jar',
      );
      final single = File('${bundle.path}/assets/jars/pan.jar');
      await single.parent.create(recursive: true);
      await single.writeAsBytes([1, 2, 3]);
      final loaded = await HotAssetOverride.loadOverride(
        'assets/jars/pan.jar',
      );
      expect(loaded!.buffer.asUint8List(), [1, 2, 3]);

      // 旧包双份落盘（assets/assets/）仍能兜底读到。
      await single.delete();
      final legacy = File('${bundle.path}/assets/assets/jars/pan.jar');
      await legacy.parent.create(recursive: true);
      await legacy.writeAsBytes([4, 5]);
      final legacyLoaded = await HotAssetOverride.loadOverride(
        'assets/jars/pan.jar',
      );
      expect(legacyLoaded!.buffer.asUint8List(), [4, 5]);
    });
  });
  test('装补丁清 dex-opt 旧 oat，宿主不被旧缓存拒开', () async {
    final tmp = await Directory.systemTemp.createTemp('hotpatch_dexopt');
    addTearDown(() async => tmp.delete(recursive: true));
    final bundle = Directory('${tmp.path}/bundle-202612154-73');
    final opt = Directory('${tmp.path}/dex-opt');
    await Directory('${bundle.path}/dex').create(recursive: true);
    await opt.create(recursive: true);
    await File('${opt.path}/classes.odex').writeAsBytes([1, 2, 3]);
    await File('${bundle.path}/dex/classes.dex').writeAsBytes([4, 5, 6]);
    expect(await clearHotPatchDexOptAt(bundle.path), isTrue);
    expect(await opt.exists(), isFalse);
    expect(
      await File('${bundle.path}/dex/classes.dex').exists(),
      isTrue,
    );
    expect(await clearHotPatchDexOptAt(''), isFalse);
  });

}
