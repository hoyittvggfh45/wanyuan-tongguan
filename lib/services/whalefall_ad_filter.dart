/// 鲸落影视式智能去广告（2026-12-30 用户令移植替换鸿蒙视界
/// 去广告）：只学鲸落（hjdhnx/Koreplay，AGPL-3.0）M3u8.purify
/// 的行为与算法思路，代码在本树自写重实现，不搬源码原文。
///
/// 五级流水（与鲸落同序）：
/// 1. 广告标记级：#EXT-X-CUE-OUT→CUE-IN 区间、SCTE35/ASSET/
///    VMAP/EXT-X-AD 信号段、DATERANGE 广告资产、广告 URI 特征
///    词与广告域名特征段整段删；
/// 2. 少数派 URL 级：分片路径前缀（或退到 host）统计，主导组
///    占比达标才删少数派，删量超 30% 整级放弃防误杀；
/// 3. EXTINF 小数精度级：正片精度占绝对多数时，非末尾短块
///    （≤12 段）精度全异于正片的整块删；
/// 4. 帧率指纹级：时长小数部分落在 24/25/30（含 NTSC 变体）
///    帧对齐特征上，主导帧率外短块整块删；
/// 5. DISCONTINUITY 短块级：≥3 块时短块（≤2 段或时长不足
///    主块 18%）且异 host/异路径/带广告特征的整块删。
/// 安全闸：总删量超 50% 或清洗后清单不可播（EXTINF 与分片
/// 不配对/无分片）整单回原清单；ENDLIST 保留；DISCONTINUITY
/// 归一（不领头、不收尾、不连排）。
///
/// 强度：conservative 只跑标记级；standard 五级全跑（鲸落
/// 原阈值）；aggressive 放宽主导占比与短块阈值（删量上限与
/// 安全闸不变）。误杀时用户可降强度或关智能去广告总开关。
enum AdCleanStrength { conservative, standard, aggressive }

typedef WhalefallCleanResult = ({
  String text,
  int removedTs,
  List<String> logs,
});

const _adUriPattern =
    r'(^|[/?&=_.-])(ads?|adv|advert(ise(ment)?)?|commercial|preroll|pre-roll|midroll|mid-roll|postroll|post-roll|sponsor|scte|vast|vmap|interstitial|bumper)([/?&=_.-]|$)';

const _adDomainKeywords = [
  'adservice',
  'adserver',
  'adsystem',
  'doubleclick',
  'googlesyndication',
  'advertising',
  '2mdn.net',
  'moatads',
  'scorecardresearch',
  'quantserve',
];

bool _isMedia(String line) => line.isNotEmpty && !line.startsWith('#');
bool _isDiscontinuity(String line) =>
    line.startsWith('#EXT-X-DISCONTINUITY') &&
    !line.startsWith('#EXT-X-DISCONTINUITY-SEQUENCE');

double? _extInfDuration(String line) {
  if (!line.startsWith('#EXTINF:')) return null;
  final rest = line.substring(8);
  final comma = rest.indexOf(',');
  return double.tryParse((comma < 0 ? rest : rest.substring(0, comma)).trim());
}

int _extInfPrecision(String line) {
  if (!line.startsWith('#EXTINF:')) return -1;
  final rest = line.substring(8);
  final comma = rest.indexOf(',');
  final value = (comma < 0 ? rest : rest.substring(0, comma)).trim();
  final dot = value.indexOf('.');
  return dot < 0 ? 0 : value.length - dot - 1;
}

int _segmentCount(List<String> lines) => lines.where(_isMedia).length;

int _adSegmentLimit(List<String> lines) {
  var total = 0.0;
  for (final l in lines) {
    total += _extInfDuration(l) ?? 0;
  }
  final minutes = total / 60;
  if (minutes <= 30) return 18;
  if (minutes <= 60) return 24;
  if (minutes <= 90) return 30;
  return 36;
}

bool _isAdSignalTag(String line) {
  if (line.startsWith('#EXT-X-DISCONTINUITY-SEQUENCE')) return false;
  return line.startsWith('#EXT-OATCLS-SCTE35') ||
      line.startsWith('#EXT-X-SCTE35') ||
      line.startsWith('#EXT-X-SPLICEPOINT-SCTE35') ||
      line.startsWith('#EXT-X-CUE') ||
      line.startsWith('#EXT-X-ASSET') ||
      line.startsWith('#EXT-X-VMAP-AD-BREAK') ||
      line.startsWith('#EXT-X-AD');
}

bool _isSegmentTag(String line) {
  if (line.startsWith('#EXT-X-DISCONTINUITY-SEQUENCE')) return false;
  return line.startsWith('#EXTINF') ||
      line.startsWith('#EXT-X-BYTERANGE') ||
      line.startsWith('#EXT-X-PROGRAM-DATE-TIME') ||
      _isDiscontinuity(line) ||
      line.startsWith('#EXT-X-PART') ||
      line.startsWith('#EXT-X-PRELOAD-HINT');
}

bool _isAdUri(String url) =>
    RegExp(_adUriPattern, caseSensitive: false).hasMatch(url);

bool _hasAdDomain(String url) {
  final lower = url.toLowerCase();
  return _adDomainKeywords.any(lower.contains);
}

bool _isAdDateRange(String line) {
  if (!line.startsWith('#EXT-X-DATERANGE')) return false;
  final lower = line.toLowerCase();
  return lower.contains('x-asset-uri') ||
      lower.contains('x-asset-list') ||
      lower.contains('scte') ||
      lower.contains('interstitial') ||
      lower.contains('vmap') ||
      lower.contains('vast') ||
      lower.contains('advert') ||
      lower.contains('commercial') ||
      lower.contains('preroll') ||
      lower.contains('midroll') ||
      lower.contains('postroll') ||
      lower.contains('bumper');
}

/// 一级：广告标记与广告特征段。
({List<String> lines, int removed}) _markerStage(List<String> input) {
  final out = <String>[];
  var pending = <String>[];
  var inBreak = false;
  var removed = 0;

  bool pendingHasSignal() => pending.any(
    (l) => l.startsWith('#EXT-X-CUE-OUT') || _isAdSignalTag(l),
  );

  void flush() {
    out.addAll(pending);
    pending = <String>[];
  }

  for (final raw in input) {
    final line = raw.trim();
    if (line.isEmpty) {
      if (pending.isEmpty) {
        out.add(raw);
      } else {
        pending.add(raw);
      }
      continue;
    }
    if (line.startsWith('#')) {
      if (line.startsWith('#EXT-X-CUE-IN')) {
        if (inBreak || pendingHasSignal()) {
          inBreak = false;
          pending = <String>[];
          continue;
        }
      }
      if (line.startsWith('#EXT-X-CUE-OUT')) {
        flush();
        inBreak = true;
        pending.add(raw);
        continue;
      }
      if (inBreak) {
        pending.add(raw);
        continue;
      }
      if (_isAdDateRange(line)) {
        flush();
        continue;
      }
      if (_isSegmentTag(line) || _isAdSignalTag(line)) {
        pending.add(raw);
      } else {
        flush();
        out.add(raw);
      }
      continue;
    }
    if (inBreak || pendingHasSignal() || _isAdUri(line) || _hasAdDomain(line)) {
      pending = <String>[];
      removed++;
      continue;
    }
    flush();
    out.add(raw);
  }
  if (!inBreak) flush();
  return (lines: out, removed: removed);
}

/// 二级：少数派 URL 前缀/host。
({List<String> lines, int removed}) _minorityStage(
  List<String> input,
  AdCleanStrength strength,
) {
  final media = input.where(_isMedia).toList();
  if (media.length < 8) return (lines: input, removed: 0);
  final dominantNeed = strength == AdCleanStrength.aggressive ? 0.7 : 0.8;

  String prefixKey(String url) {
    // 目录 + 文件名去尾部数字：seg0001/m0/m10 同组，避免鲸落
    // 原「截尾4字」在短文件名清单上把一位数正片判成少数派
    // （8k截图型实测多删10段）。
    final clean = url.split('?').first;
    final slash = clean.lastIndexOf('/');
    if (slash < 0) return clean;
    final name = clean.substring(slash + 1);
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    return '${clean.substring(0, slash + 1)}'
        '${stem.replaceAll(RegExp(r'\d+$'), '')}$ext';
  }

  String hostKey(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return '';
    return '${uri.scheme}://${uri.host}';
  }

  Map<String, int> countBy(String Function(String) keyOf) {
    final map = <String, int>{};
    for (final u in media) {
      final k = keyOf(u);
      if (k.isEmpty) continue;
      map[k] = (map[k] ?? 0) + 1;
    }
    return map;
  }

  var counts = countBy(prefixKey);
  var keyOf = prefixKey;
  var domainMode = false;
  double dominantRatio(Map<String, int> m) {
    if (m.isEmpty) return 0;
    final total = m.values.fold(0, (a, b) => a + b);
    final max = m.values.reduce((a, b) => a > b ? a : b);
    return total == 0 ? 0 : max / total;
  }

  if (counts.length <= 1) return (lines: input, removed: 0);
  if (dominantRatio(counts) < dominantNeed) {
    counts = countBy(hostKey);
    keyOf = hostKey;
    domainMode = true;
    if (counts.length <= 1 || dominantRatio(counts) < dominantNeed) {
      return (lines: input, removed: 0);
    }
    // 各 host 都很多 = 多 CDN 正片，不删。
    if (counts.values.every((c) => c > 15)) {
      return (lines: input, removed: 0);
    }
  }
  final dominant = counts.entries.reduce((a, b) => a.value >= b.value ? a : b);

  bool keep(String url) {
    final k = keyOf(url);
    if (k == dominant.key) return true;
    if (domainMode && (counts[k] ?? 0) > 15) return true;
    return false;
  }

  final out = <String>[];
  var pending = <String>[];
  var removed = 0;
  for (final raw in input) {
    final line = raw.trim();
    if (line.startsWith('#') || line.isEmpty) {
      if (_isSegmentTag(line) || line.isEmpty) {
        pending.add(raw);
      } else {
        out.addAll(pending);
        pending = <String>[];
        out.add(raw);
      }
      continue;
    }
    if (keep(line)) {
      out.addAll(pending);
      pending = <String>[];
      out.add(raw);
    } else {
      pending = <String>[];
      removed++;
    }
  }
  out.addAll(pending);
  if (removed == 0 || removed > media.length * 0.3) {
    return (lines: input, removed: 0);
  }
  return (lines: out, removed: removed);
}

class _Group {
  final List<String> lines = [];
  int segments = 0;
  int adLike = 0;
  double duration = 0;
  String host = '';
  String pathPrefix = '';

  void add(String raw) {
    lines.add(raw);
    final line = raw.trim();
    duration += _extInfDuration(line) ?? 0;
    if (line.isEmpty || line.startsWith('#')) {
      if (_isAdSignalTag(line) || _isAdDateRange(line)) adLike++;
      return;
    }
    segments++;
    if (_isAdUri(line) || _hasAdDomain(line)) adLike++;
    final uri = Uri.tryParse(line);
    if (host.isEmpty && uri != null) host = uri.host;
    if (pathPrefix.isEmpty) {
      final clean = line.split('?').first;
      final slash = clean.lastIndexOf('/');
      if (slash > 0) pathPrefix = clean.substring(0, slash + 1);
    }
  }
}

List<_Group> _groupsOf(List<String> lines) {
  final groups = <_Group>[];
  var group = _Group();
  for (final raw in lines) {
    if (_isDiscontinuity(raw.trim()) && group.segments > 0) {
      groups.add(group);
      group = _Group();
    }
    group.add(raw);
  }
  if (group.segments > 0 || group.lines.isNotEmpty) groups.add(group);
  return groups;
}

({List<String> lines, int removed}) _dropGroups(
  List<_Group> groups,
  Set<int> drop,
) {
  final out = <String>[];
  var removed = 0;
  for (var i = 0; i < groups.length; i++) {
    if (drop.contains(i)) {
      removed += groups[i].segments;
    } else {
      out.addAll(groups[i].lines);
    }
  }
  return (lines: out, removed: removed);
}

/// 三级：EXTINF 小数精度异类短块。
({List<String> lines, int removed}) _precisionStage(
  List<String> input,
  AdCleanStrength strength,
) {
  final groups = _groupsOf(input);
  if (groups.length < 2) return (lines: input, removed: 0);
  final counts = <int, int>{};
  var total = 0;
  for (final g in groups) {
    for (final l in g.lines) {
      final p = _extInfPrecision(l.trim());
      if (p < 0) continue;
      total++;
      counts[p] = (counts[p] ?? 0) + 1;
    }
  }
  if (total < 8 || counts.length < 2) return (lines: input, removed: 0);
  final major = counts.entries.reduce((a, b) => a.value >= b.value ? a : b);
  final need = strength == AdCleanStrength.aggressive ? 0.6 : 0.7;
  if (major.value / total < need) return (lines: input, removed: 0);

  final drop = <int>{};
  var removable = 0;
  for (var i = 0; i < groups.length - 1; i++) {
    final g = groups[i];
    if (g.segments == 0 || g.segments > 12) continue;
    var seen = 0;
    var mismatched = 0;
    for (final l in g.lines) {
      final p = _extInfPrecision(l.trim());
      if (p < 0) continue;
      seen++;
      if (p != major.key) mismatched++;
    }
    if (seen > 0 && mismatched == seen) {
      drop.add(i);
      removable += g.segments;
    }
  }
  if (removable == 0 ||
      removable > _adSegmentLimit(input) ||
      removable > total * 0.3) {
    return (lines: input, removed: 0);
  }
  return _dropGroups(groups, drop);
}

/// 帧对齐特征：时长小数部分是否落在某帧率的帧边界上
/// （含 23.976/29.97 NTSC 变体），容差按三位小数取整比对。
bool _frameAligned(double duration, double fps) {
  final frac = duration - duration.floorToDouble();
  if (frac <= 0) return false;
  final frames = frac * fps;
  return (frames - frames.roundToDouble()).abs() < 0.02;
}

int _exclusiveFrameRate(double duration) {
  final is30 = _frameAligned(duration, 30) || _frameAligned(duration, 29.97);
  final is25 = _frameAligned(duration, 25);
  final is24 = _frameAligned(duration, 24) || _frameAligned(duration, 23.976);
  if (is30 && !is25 && !is24) return 30;
  if (is25 && !is30 && !is24) return 25;
  if (is24 && !is30 && !is25) return 24;
  return 0;
}

/// 四级：帧率指纹异类短块。
({List<String> lines, int removed}) _frameRateStage(
  List<String> input,
  AdCleanStrength strength,
) {
  final groups = _groupsOf(input);
  if (groups.length < 2) return (lines: input, removed: 0);
  final counts = <int, int>{30: 0, 25: 0, 24: 0};
  for (final g in groups) {
    for (final l in g.lines) {
      final d = _extInfDuration(l.trim());
      if (d == null) continue;
      final fps = _exclusiveFrameRate(d);
      if (fps != 0) counts[fps] = counts[fps]! + 1;
    }
  }
  final sorted = counts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  if (sorted.first.value < 2 || sorted.first.value == sorted[1].value) {
    return (lines: input, removed: 0);
  }
  final master = sorted.first.key;

  final drop = <int>{};
  var removable = 0;
  for (var i = 0; i < groups.length - 1; i++) {
    final g = groups[i];
    if (g.segments == 0 || g.segments > 12) continue;
    var matched = 0;
    var mismatched = 0;
    for (final l in g.lines) {
      final d = _extInfDuration(l.trim());
      if (d == null) continue;
      final fps = _exclusiveFrameRate(d);
      if (fps == master) {
        matched++;
      } else if (fps != 0) {
        mismatched++;
      }
    }
    final hit = strength == AdCleanStrength.aggressive
        ? mismatched > 0
        : mismatched > 0 && mismatched >= matched;
    if (hit) {
      drop.add(i);
      removable += g.segments;
    }
  }
  if (removable == 0 || removable > _adSegmentLimit(input)) {
    return (lines: input, removed: 0);
  }
  return _dropGroups(groups, drop);
}

/// 五级：DISCONTINUITY 少数派短块。
({List<String> lines, int removed}) _shortGroupStage(
  List<String> input,
  AdCleanStrength strength,
) {
  final groups = _groupsOf(input);
  if (groups.length < 3) return (lines: input, removed: 0);
  _Group? main;
  for (final g in groups) {
    if (g.segments == 0) continue;
    final score = g.duration > 0 ? g.duration : g.segments.toDouble();
    final mainScore = main == null
        ? -1
        : (main.duration > 0 ? main.duration : main.segments.toDouble());
    if (score > mainScore) main = g;
  }
  if (main == null || main.segments < 3) return (lines: input, removed: 0);
  final ratio = strength == AdCleanStrength.aggressive ? 0.25 : 0.18;

  final drop = <int>{};
  for (var i = 0; i < groups.length; i++) {
    final g = groups[i];
    if (identical(g, main) || g.segments == 0) continue;
    final short =
        g.segments <= 2 ||
        (main.duration > 0 &&
            g.duration > 0 &&
            g.duration < main.duration * ratio);
    if (!short) continue;
    final diffHost =
        main.host.isNotEmpty && g.host.isNotEmpty && main.host != g.host;
    final diffPath =
        main.pathPrefix.isNotEmpty &&
        g.pathPrefix.isNotEmpty &&
        main.pathPrefix != g.pathPrefix;
    final adLike =
        g.adLike > 0 ||
        _hasAdDomain(g.host) ||
        _isAdUri(g.pathPrefix) ||
        diffHost ||
        (g.segments <= 2 && diffPath);
    if (adLike) drop.add(i);
  }
  if (drop.isEmpty) return (lines: input, removed: 0);
  return _dropGroups(groups, drop);
}

List<String> _normalize(List<String> input) {
  final out = <String>[];
  var seenMedia = false;
  String? pendingDiscontinuity;
  for (final raw in input) {
    final line = raw.trim();
    if (_isDiscontinuity(line)) {
      if (seenMedia) pendingDiscontinuity ??= raw;
      continue;
    }
    if (pendingDiscontinuity != null) {
      if (line.isEmpty) continue;
      if (!line.startsWith('#EXT-X-ENDLIST')) out.add(pendingDiscontinuity);
      pendingDiscontinuity = null;
    }
    if (line.isEmpty && out.isEmpty) continue;
    out.add(raw);
    if (_isMedia(line)) seenMedia = true;
  }
  return out;
}

bool _playable(List<String> lines) {
  if (lines.isEmpty || !lines.first.trim().startsWith('#EXTM3U')) {
    return false;
  }
  var media = 0;
  var pendingExtInf = false;
  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('#EXTINF')) {
      if (pendingExtInf) return false;
      pendingExtInf = true;
    } else if (_isMedia(line)) {
      media++;
      pendingExtInf = false;
    } else if (line.startsWith('#EXT-X-ENDLIST') && pendingExtInf) {
      return false;
    }
  }
  return media > 0 && !pendingExtInf;
}

/// 鲸落式五级清洗入口。[text] 须为已绝对化的媒体清单；
/// 直播滚动清单（无 ENDLIST）只跑标记级，不跑块级判定，
/// 与鲸落「点播才跑精度/帧率级」同口径且更保守。
WhalefallCleanResult whalefallPurify(
  String text, {
  AdCleanStrength strength = AdCleanStrength.standard,
}) {
  final logs = <String>[];
  final original = text.replaceAll('\r\n', '\n').split('\n');
  final totalSegments = _segmentCount(original);
  if (totalSegments == 0 || !text.contains('#EXTM3U')) {
    return (text: text, removedTs: 0, logs: logs);
  }
  final isVod = text.contains('#EXT-X-ENDLIST');
  var lines = original;
  var removed = 0;

  void apply(
    String name,
    ({List<String> lines, int removed}) Function(List<String>) stage,
  ) {
    final r = stage(lines);
    if (r.removed > 0) {
      logs.add('whalefall-$name: 删 ${r.removed} 段');
      removed += r.removed;
      lines = r.lines;
    }
  }

  apply('marker', _markerStage);
  if (strength != AdCleanStrength.conservative) {
    apply('minority', (l) => _minorityStage(l, strength));
    if (isVod && lines.any((l) => _isDiscontinuity(l.trim()))) {
      apply('precision', (l) => _precisionStage(l, strength));
      apply('framerate', (l) => _frameRateStage(l, strength));
    }
    apply('shortgroup', (l) => _shortGroupStage(l, strength));
  }

  lines = _normalize(lines);
  if (isVod && !lines.any((l) => l.trim().startsWith('#EXT-X-ENDLIST'))) {
    lines = [...lines, '#EXT-X-ENDLIST'];
  }
  // 安全闸：删过半或清洗后不可播，整单回原清单。
  if (removed > totalSegments * 0.5 || (removed > 0 && !_playable(lines))) {
    logs.add('whalefall-safety: 删 $removed/$totalSegments 过闸，回原清单');
    return (text: text, removedTs: 0, logs: logs);
  }
  return (text: lines.join('\n'), removedTs: removed, logs: logs);
}
