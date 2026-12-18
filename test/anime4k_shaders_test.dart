import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/anime4k_shaders.dart';
import 'package:path/path.dart' as p;

/// 直接从磁盘读 asset（flutter test 里不走 AssetManifest）。
class _FileBundle extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async {
    final bytes = File(key).readAsBytesSync();
    return ByteData.sublistView(Uint8List.fromList(bytes));
  }
}

void main() {
  test('关档不出链；每个档位都以 Clamp_Highlights 打头且资源文件都在', () {
    expect(anime4kShaderChain(Anime4kPreset.off), completion(''));
    expect(anime4kShaderAssets(Anime4kPreset.off), isEmpty);

    for (final preset in Anime4kPreset.values) {
      if (preset == Anime4kPreset.off) continue;
      final assets = anime4kShaderAssets(preset);
      expect(assets, isNotEmpty, reason: preset.name);
      expect(
        p.basename(assets.first),
        'Anime4K_Clamp_Highlights.glsl',
        reason: '${preset.name} 必须先压高光',
      );
      expect(
        assets.toSet().length,
        assets.length,
        reason: '${preset.name} 不许重复挂同一个着色器',
      );
      for (final asset in assets) {
        expect(
          File(asset).existsSync(),
          isTrue,
          reason: '$asset 没随包',
        );
        expect(File(asset).lengthSync(), greaterThan(200));
      }
    }
  });

  test('档位名解析：认得的往返，脏数据回关', () {
    for (final preset in Anime4kPreset.values) {
      expect(parseAnime4kPreset(preset.name), preset);
    }
    expect(parseAnime4kPreset(null), Anime4kPreset.off);
    expect(parseAnime4kPreset(''), Anime4kPreset.off);
    expect(parseAnime4kPreset('nope'), Anime4kPreset.off);
  });

  test('落盘出链：文件写入缓存目录且按位次串联', () async {
    final tmp = Directory.systemTemp.createTempSync('anime4k_test_');
    addTearDown(() => tmp.deleteSync(recursive: true));

    final chain = await anime4kShaderChain(
      Anime4kPreset.anime,
      bundle: _FileBundle(),
      cacheDir: tmp,
    );
    final parts = chain.split(Platform.isWindows ? ';' : ':');
    final expected = anime4kShaderAssets(Anime4kPreset.anime);
    expect(parts.length, expected.length);
    for (var i = 0; i < parts.length; i++) {
      final file = File(parts[i]);
      expect(file.existsSync(), isTrue, reason: parts[i]);
      expect(file.lengthSync(), File(expected[i]).lengthSync());
    }
    // 同档位再调一次复用已有文件（不报错、链一致）。
    final again = await anime4kShaderChain(
      Anime4kPreset.anime,
      bundle: _FileBundle(),
      cacheDir: tmp,
    );
    expect(again, chain);
  });

  test('关档把链清空（用于关掉已挂的 shader）', () async {
    final tmp = Directory.systemTemp.createTempSync('anime4k_test_off_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    expect(
      await anime4kShaderChain(
        Anime4kPreset.off,
        bundle: _FileBundle(),
        cacheDir: tmp,
      ),
      '',
    );
    expect(tmp.listSync(), isEmpty);
  });
}
