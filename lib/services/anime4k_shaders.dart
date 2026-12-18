/// Anime4K 画质增强（VodPlus 1.5.0 融合批）。
///
/// 六个 GLSL 着色器取自 VodPlus 1.5.0 的 assets/glsl，随包放
/// assets/vodplus/shaders/anime4k/。MPV 内核（media_kit 的 libmpv，
/// vo=gpu）通过 `glsl-shaders` 属性按顺序串联加载。
///
/// 只认内置预设：不开放任意文件路径，用户改不了要加载哪个 shader。
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 画质增强档位。顺序即菜单顺序，[off] 必须第一。
enum Anime4kPreset {
  off('关', '', []),

  /// 1080p 动漫常用一套：压高光 → CNN 还原 → 2x 放大。
  anime(
    '动漫 · 标准',
    '高光压制 + 锐利还原 + 2 倍放大，适合 1080p 及以下动画',
    [
      'Anime4K_Clamp_Highlights.glsl',
      'Anime4K_Restore_CNN_M.glsl',
      'Anime4K_Upscale_CNN_x2_M.glsl',
    ],
  ),

  /// 柔和一圈，老机型/低码率片源更稳。
  animeSoft(
    '动漫 · 柔和',
    '柔和还原 + 轻量 2 倍放大，老机型、低码率片源更稳',
    [
      'Anime4K_Clamp_Highlights.glsl',
      'Anime4K_Restore_CNN_Soft_M.glsl',
      'Anime4K_Upscale_CNN_x2_S.glsl',
    ],
  ),

  /// 降噪放大：真人片、噪点多的老片。
  denoise(
    '降噪 · 强力',
    '降噪放大 + 2 倍放大，适合真人片、噪点多的老片',
    [
      'Anime4K_Clamp_Highlights.glsl',
      'Anime4K_Upscale_Denoise_CNN_x2_M.glsl',
      'Anime4K_Upscale_CNN_x2_M.glsl',
    ],
  );

  const Anime4kPreset(this.label, this.description, this.shaders);

  final String label;
  final String description;

  /// 本档位按加载顺序排列的着色器文件名。
  final List<String> shaders;
}

/// 着色器资源目录前缀（与 pubspec.yaml 的 assets 声明一致）。
const String anime4kAssetDir = 'assets/vodplus/shaders/anime4k';

/// SharedPreferences 键：用户上次选的档位名。
const String anime4kPresetPrefsKey = 'mpv_anime4k_preset';

/// 档位名解析：认不出（空串、旧值、脏数据）一律回 [Anime4kPreset.off]。
Anime4kPreset parseAnime4kPreset(String? raw) {
  for (final preset in Anime4kPreset.values) {
    if (preset.name == raw) return preset;
  }
  return Anime4kPreset.off;
}

/// [preset] 对应的资源路径列表（按加载顺序）；[off] 返回空列表。
List<String> anime4kShaderAssets(Anime4kPreset preset) => [
  for (final name in preset.shaders) '$anime4kAssetDir/$name',
];

/// 读取上次保存的档位。读盘失败一律回 [Anime4kPreset.off]。
Future<Anime4kPreset> loadAnime4kPreset() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    return parseAnime4kPreset(prefs.getString(anime4kPresetPrefsKey));
  } catch (_) {
    return Anime4kPreset.off;
  }
}

/// 保存档位（内存里已生效，落盘失败不抛）。
Future<void> saveAnime4kPreset(Anime4kPreset preset) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(anime4kPresetPrefsKey, preset.name);
  } catch (_) {}
}

/// 把档位的着色器落到临时目录（libmpv 只吃文件路径，不吃 asset 路径），
/// 返回可直接交给 mpv `glsl-shaders` 属性的串联串（未开启返回空串）。
///
/// [cacheDir] 不传用 [Directory.systemTemp]（测试可注入）；同一目录下
/// 同名文件已存在且大小一致就复用，不重复写盘。
Future<String> anime4kShaderChain(
  Anime4kPreset preset, {
  AssetBundle? bundle,
  Directory? cacheDir,
}) async {
  if (preset == Anime4kPreset.off) return '';
  final assets = anime4kShaderAssets(preset);
  if (assets.isEmpty) return '';
  final source = bundle ?? rootBundle;
  final base = cacheDir ?? Directory.systemTemp;
  final dir = Directory(p.join(base.path, 'vodplus_anime4k'));
  if (!await dir.exists()) await dir.create(recursive: true);
  final paths = <String>[];
  for (final asset in assets) {
    final data = await source.load(asset);
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final file = File(p.join(dir.path, p.basename(asset)));
    if (!await file.exists() || await file.length() != bytes.length) {
      await file.writeAsBytes(bytes, flush: true);
    }
    paths.add(file.path);
  }
  // mpv 在类 Unix 上按 ':' 分隔，Windows 上按 ';'。
  return paths.join(Platform.isWindows ? ';' : ':');
}
