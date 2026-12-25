import 'dart:async';

import 'package:flutter/foundation.dart';

import 'listening_session.dart';

/// 同屏预览播放器共享预算：首页 hero + 胶片轮播 + 列表封面预览
/// 合并计，总上限 [maxTotal]。
///
/// 名额口径（2026-12-09 用户令）：列表封面预览一次播 6 部，
/// 往上滑播下面几部、前面滚出的自动停（协调器按可见比例
/// 挑选，滚出即收回名额）。hero/胶片带名额并入总封顶
/// [maxTotal]=8：hero 1 + 胶片带 ≤2 + 封面 6，封面预留
/// [coverReserve]=6 不许被胶片带挤占——胶片带 pinned 常驻
/// 时网格封面仍恒有 6 个；hero 在播时胶片带收紧到 1，
/// 总并发不超 8 防卡顿发热。弱网降级不变（停留门槛+
/// 失败冷却在协调器层）。
///
/// 闪退防护（2026-12-22 反馈：女优库/短剧/点播打开等一下闪退、
/// 直播不闪、打开不操作不久闪退）：8 个原生预览解码器各带
/// 50 秒缓冲，点开详情正式播放器再叠一个，低内存机型被系统
/// 杀进程。两道闸：①正式视频播放器在场时预览名额全收回
/// （[formalActive]，详情/全屏/直播起播即停列表预览）；
/// ②系统内存预警后本会话降档（[pressureReduced]，封面 3、
/// 总 4），不再按满额建解码器。另预览建播错峰
/// （[waitPreviewStartSlot]），6 部不同一帧齐建。
class PreviewPlayerBudget {
  PreviewPlayerBudget._() {
    // 会话级压制：换章时旧播放器先 dispose、新播放器取流
    // 数秒后才 create，按播放器计数 listeningActive 会在
    // 换章间隙掉回 0，首页预览整批回潮重建解码器——听一
    // 章（十几分钟）回潮一次，正是「听一段时间就重启」
    // 的周期（三报）。会话还在就恒压制，不认播放器间隙。
    ListeningSession.instance.addListener(_syncListening);
  }
  static final PreviewPlayerBudget instance = PreviewPlayerBudget._();

  void _syncListening() {
    final floor = ListeningSession.instance.active ? 1 : 0;
    final value = _listeningPlayers.length > floor
        ? _listeningPlayers.length
        : floor;
    if (listeningActive.value != value) listeningActive.value = value;
  }

  static const int maxTotal = 8;

  /// 给列表封面预览预留的名额，胶片带不许占。
  static const int coverReserve = 6;

  /// 列表封面预览同屏并发上限：一次播 6 部，多了不播
  /// （hero/胶片不在播时也不许封面自己占满总封顶）。
  static const int coverMax = 6;

  /// 内存预警降档后的上限（本会话内不回升，防反复触顶被杀）。
  static const int reducedMaxTotal = 4;
  static const int reducedCoverMax = 3;

  /// 预览建播错峰间隔：一部建播后下一部至少隔这么久，
  /// 防 6 个解码器同帧齐建的内存/编解码峰值。
  static const Duration previewStartStagger = Duration(milliseconds: 300);

  /// hero 当前是否占着一个预览名额（0/1）。
  final ValueNotifier<int> heroActive = ValueNotifier<int>(0);

  /// 胶片带当前在播总数（各带按实例聚合上报，封面据此让名额）。
  final ValueNotifier<int> filmStripActive = ValueNotifier<int>(0);

  /// 正式视频播放器在场数（详情/全屏/直播/短剧 feed）：
  /// >0 时预览名额全收回，正式播放独占解码器与带宽。
  final ValueNotifier<int> formalActive = ValueNotifier<int>(0);

  /// 听书/朗读在播数（2026-12-24 用户报听书听着听着软件自动
  /// 重启）：此前纯音频明确不压制预览，听书页盖住首页后 8 个
  /// 预览解码器仍在后台解码（预览面无 RouteAware 停播），叠加
  /// 热补丁后台下载，低内存/卓易通容器把进程杀掉，前台服务
  /// 又把软件拉起，看着就是自动重启。听书在播时预览名额全
  /// 收回，暂停/关闭听书后恢复。
  final ValueNotifier<int> listeningActive = ValueNotifier<int>(0);

  /// 本会话是否已收到系统内存预警并降档。
  final ValueNotifier<bool> pressureReduced = ValueNotifier<bool>(false);

  final _stripCounts = <Object, int>{};
  final _formalPlayers = <Object>{};
  final _listeningPlayers = <Object>{};
  static final _defaultStripKey = Object();

  int get effectiveMaxTotal =>
      pressureReduced.value ? reducedMaxTotal : maxTotal;
  int get effectiveCoverMax =>
      pressureReduced.value ? reducedCoverMax : coverMax;
  int get effectiveCoverReserve =>
      pressureReduced.value ? reducedCoverMax : coverReserve;

  /// 单条胶片带可占上限（已扣 hero 与封面预留）。
  int get filmStripCap {
    if (formalActive.value > 0 || listeningActive.value > 0) return 0;
    final cap = effectiveMaxTotal - heroActive.value - effectiveCoverReserve;
    return cap < 0 ? 0 : cap;
  }

  /// 指定胶片带实例还可占多少：多条带（影视/演员库/短剧各一条，
  /// IndexedStack 下同时挂载）共享同一上限，不许各占一份把
  /// 封面预留挤掉。旧实现各带上报互相覆盖，总数失真。
  int filmStripCapFor(Object key) {
    final others = filmStripActive.value - (_stripCounts[key] ?? 0);
    final cap = filmStripCap - others;
    return cap < 0 ? 0 : cap;
  }

  /// 封面预览可用名额：总上限扣 hero 与胶片带在播，再封顶
  /// [effectiveCoverMax]。胶片带守 [filmStripCap] 时恒为预留数
  /// （hero 在播时 strip 上限同步收紧，预留不被挤）。
  int get coverCap {
    if (formalActive.value > 0 || listeningActive.value > 0) return 0;
    final cap = effectiveMaxTotal - heroActive.value - filmStripActive.value;
    if (cap < 0) return 0;
    return cap > effectiveCoverMax ? effectiveCoverMax : cap;
  }

  void setHeroActive(bool active) {
    final value = active ? 1 : 0;
    if (heroActive.value != value) heroActive.value = value;
  }

  void setFilmStripActive(int count) =>
      setFilmStripActiveFor(_defaultStripKey, count);

  void setFilmStripActiveFor(Object key, int count) {
    if (count <= 0) {
      _stripCounts.remove(key);
    } else {
      _stripCounts[key] = count;
    }
    final total = _stripCounts.values.fold(0, (a, b) => a + b);
    if (filmStripActive.value != total) filmStripActive.value = total;
  }

  /// 正式视频播放器建成：预览全停让路。按实例记账防重复计数。
  void formalStarted(Object player) {
    if (_formalPlayers.add(player)) {
      formalActive.value = _formalPlayers.length;
    }
  }

  void formalStopped(Object player) {
    if (_formalPlayers.remove(player)) {
      formalActive.value = _formalPlayers.length;
    }
  }

  /// 听书/朗读起播：预览全停让路（防后台解码叠加杀进程重启）。
  void listeningStarted(Object player) {
    _listeningPlayers.add(player);
    _syncListening();
  }

  void listeningStopped(Object player) {
    _listeningPlayers.remove(player);
    _syncListening();
  }

  /// 系统内存预警（Flutter didHaveMemoryPressure / 小米公平内存
  /// TRIM）：本会话降档并通知各预览面立即收回超额播放器。
  /// 只降不升——预警说明已贴近查杀线，回升等于再触顶。
  void noteMemoryPressure() {
    if (!pressureReduced.value) pressureReduced.value = true;
  }

  Future<void> _startGate = Future<void>.value();
  DateTime? _lastStartGrant;

  /// 预览建播错峰闸：调用方取流成功、建原生播放器前 await。
  /// 串行发放名额，相邻两次发放至少隔 [previewStartStagger]；
  /// 排队期间调用方自行核对 generation/wanted 是否已失效。
  int _startQueue = 0;

  Future<void> waitPreviewStartSlot() {
    // 快速通道：无人排队且距上次发放已过间隔，立即发放，
    // 不给正常起播平添微任务延迟。
    final last = _lastStartGrant;
    if (_startQueue == 0 &&
        (last == null ||
            DateTime.now().difference(last) >= previewStartStagger)) {
      _lastStartGrant = DateTime.now();
      return Future<void>.value();
    }
    _startQueue++;
    final previous = _startGate;
    final completer = Completer<void>();
    _startGate = completer.future;
    return previous.then((_) async {
      final last = _lastStartGrant;
      if (last != null) {
        final wait = previewStartStagger - DateTime.now().difference(last);
        if (wait > Duration.zero) await Future<void>.delayed(wait);
      }
      _lastStartGrant = DateTime.now();
      _startQueue--;
      completer.complete();
    });
  }

  @visibleForTesting
  void resetForTest() {
    heroActive.value = 0;
    _stripCounts.clear();
    filmStripActive.value = 0;
    _formalPlayers.clear();
    formalActive.value = 0;
    _listeningPlayers.clear();
    _syncListening();
    pressureReduced.value = false;
    _startGate = Future<void>.value();
    _startQueue = 0;
    _lastStartGrant = null;
  }
}
