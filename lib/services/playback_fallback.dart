import 'package:shared_preferences/shared_preferences.dart';

// 播放失败自动回退（同步批 A6）。失败分类与档位语义学魔蚁
// easytv-learn 的 player_core_fallback（分类判定序、四档门禁、
// 每步只试一次的编排），阶梯按修仙版自己的播放路重定义——
// 修仙版没有多核，页内能自动执行的只有三步：
//   1. refreshSource 换新地址重取（源地址可能过期/被限流）
//   2. switchVariant 换变体（同集另一档清晰度/另一路流）
//   3. decoderSoft   换解码路（会话内切软解重建，退出播放页恢复）
// 「换线路/换源」在修仙版是详情页与换源弹层的手动动作，播放页
// 内没有线路模型，不假装能自动切：三步走完回 null，错误交给
// 既有报错界面（那里有重试与换源入口）。
// 与用户侧报错分类（PlaybackIssue）分工：那套决定报错文案，
// 这套只决定还试不试下一步，两套不合并。

/// 失败分类。判定顺序定死：格式 → 解码 → 网络 → 其他。
/// 格式先于解码：「格式不支持」常与 codec 同现，先判格式才能
/// 让「仅解码类」档位把它算作可回退的格式问题；网络后于解码：
/// 解码错误文案偶尔带流地址里的 http 字样，先判解码避免误判。
/// stalledFirstFrame 不走文本判定：它是首帧看门狗的结构化定性
/// （见 [FirstFrameTimeoutException]），文本里带 timeout 字样也
/// 不许被误判成网络类。
enum PlaybackFailureKind {
  decode,
  network,
  formatUnsupported,
  other,
  stalledFirstFrame,
}

/// 首帧看门狗超时（F1）：源已拿到、播放器已建好，但截止时间内
/// 一直没出首帧（含永远 buffering）。这类卡死既不产生播放器错误
/// 事件、也进不了「已出画后位置不动」的卡死守卫，只能由看门狗
/// 以专用异常送进 _fail，让回退阶梯与错误层接管。文案走
/// PlaybackIssue.stalledFirstFrame，不许冒充取流失败。
class FirstFrameTimeoutException implements Exception {
  const FirstFrameTimeoutException();

  @override
  String toString() => 'FirstFrameTimeoutException: no first frame rendered';
}

const List<String> _formatKeywords = <String>[
  '格式不支持',
  '不支持该格式',
  '容器不支持',
  'unsupported format',
  'format not supported',
  'unsupported container',
  'unknown format',
  'unrecognized format',
  'invalid data found',
  'moov atom not found',
  'error_code_parser',
  'parser_exception',
  'no playable stream',
  'demuxer failed',
  'failed to open demuxer',
];

const List<String> _decodeKeywords = <String>[
  '解码',
  '无法解码',
  '解码器',
  '渲染失败',
  'decode',
  'decoder',
  'codec',
  'mediacodec',
  'hwdec',
  'video_decoder',
  'audio_decoder',
  'error_code_decoder',
  'decoder_init_failed',
  'decoder_query_failed',
  'no decoder',
  'rendering failed',
  'renderer error',
  'error_code_renderer',
];

const List<String> _networkKeywords = <String>[
  '网络',
  '连接',
  '超时',
  '断网',
  '无法加载',
  '加载失败',
  'network',
  'timeout',
  'timed out',
  'socket',
  'dns',
  'failed host lookup',
  'connection refused',
  'connection reset',
  'reset by peer',
  'unreachable',
  'http error',
  'error_code_io',
  'io_network',
  '502 bad',
  '503 service',
  '504 gateway',
  '500 internal',
  '404 not found',
  'failed to load resource',
];

/// 把错误文本（+可选结构化错误码）拼成小写串做关键词分类。
PlaybackFailureKind classifyPlaybackFailureText(String text, {int? code}) {
  final haystack = '${code ?? ''} $text'.toLowerCase();
  bool hits(List<String> keywords) =>
      keywords.any((keyword) => haystack.contains(keyword));
  if (hits(_formatKeywords)) return PlaybackFailureKind.formatUnsupported;
  if (hits(_decodeKeywords)) return PlaybackFailureKind.decode;
  if (hits(_networkKeywords)) return PlaybackFailureKind.network;
  return PlaybackFailureKind.other;
}

PlaybackFailureKind classifyPlaybackFailure(Object error) =>
    error is FirstFrameTimeoutException
    ? PlaybackFailureKind.stalledFirstFrame
    : classifyPlaybackFailureText(error.toString());

/// 回退档位（魔蚁四档同语义）：存 SharedPreferences 键
/// `playerCoreFallbackMode`，解析不到回默认 all。
enum PlaybackFallbackMode {
  all('all', '全回退', '任何播放失败都自动按阶梯重试'),
  decodeOnly('decode_only', '仅解码类回退', '只有解码失败或格式不支持才自动重试'),
  playerOnly('player_only', '仅播放器回退', '网络失败不重试（换路解决不了断网），其余自动重试'),
  off('off', '关', '不自动重试，失败直接报错');

  const PlaybackFallbackMode(this.id, this.label, this.description);

  final String id;
  final String label;
  final String description;

  bool allows(PlaybackFailureKind kind) => switch (this) {
    PlaybackFallbackMode.all => true,
    PlaybackFallbackMode.decodeOnly =>
      kind == PlaybackFailureKind.decode ||
          kind == PlaybackFailureKind.formatUnsupported,
    PlaybackFallbackMode.playerOnly => kind != PlaybackFailureKind.network,
    PlaybackFallbackMode.off => false,
  };

  static PlaybackFallbackMode fromId(String? id) =>
      PlaybackFallbackMode.values.firstWhere(
        (mode) => mode.id == id,
        orElse: () => PlaybackFallbackMode.all,
      );

  static const String prefsKey = 'playerCoreFallbackMode';

  static Future<PlaybackFallbackMode> load() async {
    final prefs = await SharedPreferences.getInstance();
    return fromId(prefs.getString(prefsKey));
  }

  static Future<void> save(PlaybackFallbackMode mode) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefsKey, mode.id);
  }
}

/// 修仙版回退阶梯（顺序定死，见文件头）。
enum PlaybackFallbackStep { refreshSource, switchVariant, decoderSoft }

/// 一集一次的回退会话：换集/重新装载即 reset。每步最多执行
/// 一次，绝不回头重试同一步；档位不允许该类失败时 advance
/// 直接回 null（错误抛给用户）。
class PlaybackFallbackController {
  PlaybackFallbackController({
    this.mode = PlaybackFallbackMode.all,
    List<PlaybackFallbackStep> ladder = PlaybackFallbackStep.values,
  }) : _ladder = List<PlaybackFallbackStep>.unmodifiable(ladder);

  PlaybackFallbackMode mode;
  List<PlaybackFallbackStep> _ladder;
  final Set<PlaybackFallbackStep> _tried = <PlaybackFallbackStep>{};
  final List<PlaybackFallbackStep> _attemptOrder = <PlaybackFallbackStep>[];

  /// 按当前集的实际条件收窄阶梯（如没有第二档变体就去掉
  /// switchVariant、解码已是软解就去掉 decoderSoft）。
  void configure({List<PlaybackFallbackStep>? ladder}) {
    if (ladder != null) {
      _ladder = List<PlaybackFallbackStep>.unmodifiable(ladder);
    }
  }

  void reset({PlaybackFallbackMode? mode}) {
    if (mode != null) this.mode = mode;
    _tried.clear();
    _attemptOrder.clear();
  }

  List<PlaybackFallbackStep> get attemptOrder =>
      List<PlaybackFallbackStep>.unmodifiable(_attemptOrder);

  bool get hasUntried => _ladder.any((step) => !_tried.contains(step));

  /// 取下一步：档位拦截或阶梯走完回 null。
  PlaybackFallbackStep? advance(PlaybackFailureKind kind) {
    if (!mode.allows(kind)) return null;
    for (final step in _ladder) {
      if (_tried.add(step)) {
        _attemptOrder.add(step);
        return step;
      }
    }
    return null;
  }
}

/// 首帧截止（F1）：播放器 create 完成、订阅就绪后 arm，首帧到达
/// 即 satisfy；到期仍未出首帧判为播放段卡死。纯判定类（对照
/// PlaybackStallGuard 的形态，时间由调用方注入），一次性 Timer
/// 由播放页持有：到期时页面再核对播放器确实没有首帧才发失败，
/// 本类只管「装没装、满没满足、过没过期」。
class FirstFrameDeadline {
  FirstFrameDeadline({this.timeout = const Duration(seconds: 15)});

  /// 首帧截止时长：与静默重试 20 秒窗口同量级，比它短，好让
  /// 看门狗触发的失败还能落进当次装载的静默重试窗口里走阶梯。
  final Duration timeout;

  DateTime? _armedAt;
  bool _satisfied = true;

  void arm(DateTime now) {
    _armedAt = now;
    _satisfied = false;
  }

  void satisfy() {
    _satisfied = true;
  }

  void disarm() {
    _armedAt = null;
    _satisfied = true;
  }

  /// 已 arm 且首帧还没到。
  bool get pending => _armedAt != null && !_satisfied;

  bool expired(DateTime now) {
    final armedAt = _armedAt;
    if (armedAt == null || _satisfied) return false;
    return now.difference(armedAt) >= timeout;
  }
}

/// 引擎站集 id 的线路 flag：`<flag>\u0001<playId>`，无分隔回空。
String episodeLineFlag(String itemId) {
  final sep = itemId.indexOf('\u0001');
  return sep <= 0 ? '' : itemId.substring(0, sep);
}

/// 取址/起播失败自动换备选线路（2026-12-13 HEYZO-0469 网盘
/// 诊断：avdb 线 playrandom 被盾，静默重试同线 4 次全灭后直接
/// 报错，其余线路没试）：在集表里找另一条线路（flag 不同、
/// 未试过）的同序号集——同 flag 内的序号对位到新 flag 同序号，
/// 新 flag 集数不够退它第一集。当前集无 flag（直链集，如
/// MemoJav 点播的 direct 集，JUNY-117 诊断）时此前直接回
/// null 不换线：改认集表里未试过的带 flag 线、再认未试过的
/// 无 flag 集（靠 [triedIndexes] 记账防来回弹）。找不到回 null。
int? alternateLineEpisodeIndex(
  List<String> itemIds,
  int currentIndex,
  Set<String> triedFlags, {
  Set<int> triedIndexes = const {},
}) {
  if (currentIndex < 0 || currentIndex >= itemIds.length) return null;
  final currentFlag = episodeLineFlag(itemIds[currentIndex]);
  var ordinal = 0;
  if (currentFlag.isNotEmpty) {
    for (var i = 0; i < currentIndex; i++) {
      if (episodeLineFlag(itemIds[i]) == currentFlag) ordinal++;
    }
  }
  final byFlag = <String, List<int>>{};
  for (var i = 0; i < itemIds.length; i++) {
    if (i == currentIndex || triedIndexes.contains(i)) continue;
    final flag = episodeLineFlag(itemIds[i]);
    if (flag.isEmpty || flag == currentFlag || triedFlags.contains(flag)) {
      continue;
    }
    byFlag.putIfAbsent(flag, () => []).add(i);
  }
  if (byFlag.isNotEmpty) {
    final indexes = byFlag.values.first;
    return indexes[ordinal < indexes.length ? ordinal : 0];
  }
  // 无带 flag 备选：未试过的无 flag 集也算一条备选线。
  for (var i = 0; i < itemIds.length; i++) {
    if (i == currentIndex || triedIndexes.contains(i)) continue;
    if (episodeLineFlag(itemIds[i]).isEmpty) return i;
  }
  return null;
}

/// 直播多线路失效自动切换（2026-12-20 用户令全部区域线路
/// 失效自动切换）：当前线路判死后挑下一条没试过的线路，
/// 全试完回 null 交报错卡。手动切频道/切线路时调用方清
/// [triedRoutes] 重新计。
int? nextUntriedRoute(int currentRoute, int routeCount, Set<int> triedRoutes) {
  if (routeCount <= 1) return null;
  for (var step = 1; step < routeCount; step++) {
    final candidate = (currentRoute + step) % routeCount;
    if (!triedRoutes.contains(candidate)) return candidate;
  }
  return null;
}
