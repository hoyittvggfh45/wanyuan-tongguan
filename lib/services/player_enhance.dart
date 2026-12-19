/// 播放器增强纯函数层（Momomo79 批7）：倍速 HUD 状态、最高清晰度
/// 自动选、剧场舞台高度、音频输出设备分类。只放可单测的判定，
/// 控件与通道接线在各自文件里，不在这里碰平台。
library;

import 'episode_source_cache.dart';
import 'quality_memory.dart';

// ── 倍速 ──────────────────────────────────────────────────────────────

/// 内嵌播放器倍速循环档（与 FilmInlinePlayer 原档位一致，不改口径）。
const List<double> playerSpeedSteps = <double>[1.0, 1.25, 1.5, 2.0, 0.5];

/// 当前档的下一档；当前值不在档位表里（面板选的 0.75 等）时从
/// 1.0 档的下一档继续，不跳回表头打断用户预期。
double nextPlayerSpeed(double current) {
  final index = playerSpeedSteps.indexOf(current);
  if (index < 0) return playerSpeedSteps[1];
  return playerSpeedSteps[(index + 1) % playerSpeedSteps.length];
}

/// 倍速文案：整数档写 `1.0x`，小数档去尾零写 `1.5x`/`1.25x`
/// （底栏与 HUD 共用，两处不许写出两个样子）。
String playerSpeedLabel(double rate) {
  if (rate.truncateToDouble() == rate) {
    return '${rate.toStringAsFixed(1)}x';
  }
  final fixed = rate.toStringAsFixed(2);
  return '${fixed.endsWith('0') ? fixed.substring(0, fixed.length - 1) : fixed}x';
}

/// 倍速 HUD 的状态：选档瞬间亮起、到时自隐。时间由调用方注入
/// （毫秒时钟），纯函数可测；控件侧只负责 Timer 到时重绘。
class SpeedHudState {
  const SpeedHudState({this.rate = 1.0, this.visibleUntilMs = 0});

  final double rate;
  final int visibleUntilMs;

  static const int displayMs = 900;

  SpeedHudState show(double nextRate, int nowMs) =>
      SpeedHudState(rate: nextRate, visibleUntilMs: nowMs + displayMs);

  bool isVisibleAt(int nowMs) => nowMs < visibleUntilMs;

  String get label => playerSpeedLabel(rate);
}

// ── 清晰度 ────────────────────────────────────────────────────────────

/// 一档清晰度的可比分数：名字里能认出的档位优先（`1080P`/`4K`/
/// `2K`），认不出再用取流给的像素高。名字优先是因为竖屏流的
/// height 是长边（720P 竖屏 height=1280），直接比 height 会把
/// 竖屏 720P 排到横屏 1080P 前面；同为竖屏时名字分也单调。
/// 线路名（`线路1`/`HEVC`/`原画` 无高度）分数为 0 = 不是清晰度档。
int variantQualityScore(EpisodeVariant variant) =>
    qualityScoreOf(variant.name, variant.height);

/// 清晰度档从高到低排（同分保原序，Dart sort 不稳定所以带下标比）。
/// 分数为 0 的线路档排最后、保原序，选档表里不丢条目。
List<EpisodeVariant> sortedVariantsByQuality(List<EpisodeVariant> variants) {
  final indexed = <(int, EpisodeVariant)>[
    for (var i = 0; i < variants.length; i++) (i, variants[i]),
  ];
  indexed.sort((a, b) {
    final byScore = variantQualityScore(
      b.$2,
    ).compareTo(variantQualityScore(a.$2));
    return byScore != 0 ? byScore : a.$1.compareTo(b.$1);
  });
  return [for (final entry in indexed) entry.$2];
}

/// 表里最高的清晰度档；全是线路档（分数 0）时返回 null——线路
/// 不是清晰度，不许拿「线路1」冒充最高画质自动切过去。
EpisodeVariant? highestQualityVariant(List<EpisodeVariant> variants) {
  EpisodeVariant? best;
  var bestScore = 0;
  for (final variant in variants) {
    final score = variantQualityScore(variant);
    if (score > bestScore) {
      best = variant;
      bestScore = score;
    }
  }
  return best;
}

/// 起播自动选档：用户选过的档（[rememberedName] 精确名优先，
/// 名字认不出再按持久化的高度分 [rememberedHeight] 认领——
/// 同一档跨集/跨站名字写法不同、重启后名字也可能对不上，
/// 高度分是上游 `__quality_height_v1` 的认领口径）永远
/// 优先；没选过才自动上最高档，但只在主地址本身就在档位表里
/// （完整阶梯）且最高档确实比主地址高时才切。主地址不在表里
/// 说明 variants 只是备选线路/兜底档（如 360P 公开直链），主
/// 地址是站方选定的正片，自动切备选反而降档，不切。
/// 返回 null = 用主地址原样起播。
EpisodeVariant? resolveAutoVariant(
  List<EpisodeVariant> variants, {
  required String currentUrl,
  String? rememberedName,
  int? rememberedHeight,
}) {
  if (rememberedName != null) {
    for (final variant in variants) {
      if (variant.name == rememberedName) return variant;
    }
  }
  if (rememberedHeight != null && rememberedHeight > 0) {
    // 高度认领：同分精确档优先；没有同分退到不超过记住高度的
    // 最高档（用户选 720 是嫌 1080 卡/费流量，退 480 也别
    // 擅自上 1080）；全比记住的高才取最低的那档。
    EpisodeVariant? atOrBelow;
    EpisodeVariant? lowestAbove;
    for (final variant in variants) {
      final score = variantQualityScore(variant);
      if (score <= 0) continue;
      if (score == rememberedHeight) return variant;
      if (score < rememberedHeight) {
        if (atOrBelow == null || score > variantQualityScore(atOrBelow)) {
          atOrBelow = variant;
        }
      } else if (lowestAbove == null ||
          score < variantQualityScore(lowestAbove)) {
        lowestAbove = variant;
      }
    }
    final claimed = atOrBelow ?? lowestAbove;
    if (claimed != null) return claimed;
  }
  EpisodeVariant? current;
  for (final variant in variants) {
    if (variant.url == currentUrl) {
      current = variant;
      break;
    }
  }
  if (current == null) return null;
  final highest = highestQualityVariant(variants);
  if (highest == null || highest.url == currentUrl) return null;
  if (variantQualityScore(highest) <= variantQualityScore(current)) {
    return null;
  }
  return highest;
}

// ── 剧场模式 ──────────────────────────────────────────────────────────

/// 剧场模式舞台高：普通态竖屏 16:9 全宽、横屏限高屏高 62%
/// （与详情页钉顶播放器原口径一致）；剧场态竖屏放大到屏高
/// 72%（详情内容被压到下方小条，仍可滑看选集）、横屏放大到
/// 屏高 90%（沉浸看片，下方留一线详情）。剧场态不小于普通态，
/// 矮屏上放大不动就保持普通态，不把画面缩回去。
double theaterStageHeight({
  required double screenWidth,
  required double screenHeight,
  required bool theater,
}) {
  final landscape = screenWidth > screenHeight;
  final normal = landscape ? screenHeight * 0.62 : screenWidth * 9 / 16;
  if (!theater) return normal;
  final enlarged = screenHeight * (landscape ? 0.9 : 0.72);
  return enlarged < normal ? normal : enlarged;
}

// ── 音频输出设备 ──────────────────────────────────────────────────────

/// 音频输出归类（安卓 AudioDeviceInfo.type 的归并）。系统路由
/// 本身由系统策略决定（见设置页说明），这里只做「当前有哪些
/// 输出可用」的如实呈现，不假装能强制切换。
enum AudioOutputKind { speaker, bluetooth, wired, other }

String audioOutputKindLabel(AudioOutputKind kind) => switch (kind) {
  AudioOutputKind.speaker => '扬声器',
  AudioOutputKind.bluetooth => '蓝牙',
  AudioOutputKind.wired => '有线耳机',
  AudioOutputKind.other => '其他输出',
};

/// AudioDeviceInfo.type 常量归并（数值取安卓公开常量）：
/// 2 内置扬声器；8 蓝牙 A2DP / 26 BLE 耳机 / 27 BLE 扬声器；
/// 3 有线耳机 / 4 有线头戴 / 11 USB 设备 / 22 USB 耳机。
AudioOutputKind classifyAudioDeviceType(int type) => switch (type) {
  2 => AudioOutputKind.speaker,
  8 || 26 || 27 => AudioOutputKind.bluetooth,
  3 || 4 || 11 || 22 => AudioOutputKind.wired,
  _ => AudioOutputKind.other,
};

/// 当前可用输出种类（去重、按扬声器→蓝牙→有线→其他排）。
List<AudioOutputKind> summarizeAudioOutputs(List<int> deviceTypes) {
  final kinds = deviceTypes.map(classifyAudioDeviceType).toSet();
  return [
    for (final kind in AudioOutputKind.values)
      if (kinds.contains(kind)) kind,
  ];
}
