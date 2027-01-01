import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerPhase;

import '../services/film_strip_preview_preferences.dart';
import '../services/native_player.dart';
import '../services/preview_player_budget.dart';
import 'film_strip/film_strip_preview.dart'
    show FilmStripSource, kFilmStripPreviewLoop, kFilmStripResolveTimeout;

/// 封面预览取流：回可直接交给 NativePlayer 的地址，失败回 null。
typedef CoverPreviewResolver = Future<FilmStripSource?> Function();

/// 可见比例达到此值才算候选（卡片大半在屏内）。
const double kCoverPreviewMinRatio = 0.6;

/// 停留多久才起播：快速滑动路过的卡不取流，防请求风暴（弱网降级）。
const Duration kCoverPreviewDwell = Duration(milliseconds: 600);

/// 取流失败冷却：同一 id 冷却期内不再试，留封面。
const Duration kCoverPreviewFailCooldown = Duration(minutes: 5);

/// 候选挑选（纯函数，可单测）：可见比例 ≥[kCoverPreviewMinRatio]
/// 且停留够久的，按比例降序（同比例停留久的先）取前 [cap] 个。
List<String> coverPreviewPickedIds({
  required Map<String, ({double ratio, Duration dwell})> candidates,
  required int cap,
}) => coverPreviewPicked(candidates: candidates, cap: cap);

/// 同上，键可为任意标识（协调器按卡实例记账，见下）。
List<T> coverPreviewPicked<T>({
  required Map<T, ({double ratio, Duration dwell})> candidates,
  required int cap,
}) {
  if (cap <= 0) return const [];
  final eligible =
      [
        for (final entry in candidates.entries)
          if (entry.value.ratio >= kCoverPreviewMinRatio &&
              entry.value.dwell >= kCoverPreviewDwell)
            entry,
      ]..sort((a, b) {
        final byRatio = b.value.ratio.compareTo(a.value.ratio);
        return byRatio != 0 ? byRatio : b.value.dwell.compareTo(a.value.dwell);
      });
  return [for (final entry in eligible.take(cap)) entry.key];
}

/// 全局封面预览协调：所有视频列表卡片共用一个名额池，
/// 一次播 6 部（[PreviewPlayerBudget.coverMax]），与 hero/胶片带
/// 合并计 ≤[PreviewPlayerBudget.maxTotal]，预算给封面预留 6 个
/// 名额（见 PreviewPlayerBudget），胶片带 pinned 常驻也不许挤占。
/// 往上滑时前面卡滚出视口比例跌破门槛即被收回名额停播，
/// 名额转给下面新进入的卡（停留门槛防快速滑动请求风暴）。
class CoverPreviewCoordinator {
  CoverPreviewCoordinator._();
  static final CoverPreviewCoordinator instance = CoverPreviewCoordinator._();

  // 按卡实例记账，不按 previewId：同站同作品可同时出现在
  // 首页影视区与站点网格（IndexedStack 双挂载），旧实现同 id
  // 互相覆盖、只剩一张被协调。previewId 只管失败冷却。
  final _entries = <_CoverPreviewEntry, String>{};
  final _failedAt = <String, DateTime>{};
  Timer? _pollTimer;

  /// 上一轮各卡可见比例：判列表是不是还在动（见 [_sync] 滚动门）。
  final _lastRatios = <_CoverPreviewEntry, double>{};

  /// 同步合并标记：滚动时一帧内几十张卡进出视口（注册/注销），
  /// 旧实现每次注销都同步全表扫描（每卡 localToGlobal 走渲染树），
  /// 一帧扫几十遍就是滑动卡顿。一帧最多真同步一次。
  bool _syncScheduled = false;

  void _scheduleSync() {
    if (_syncScheduled) return;
    _syncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      _sync();
    });
  }

  void _register(String id, _CoverPreviewEntry entry) {
    _entries[entry] = id;
    _pollTimer ??= Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => _sync(),
    );
    _scheduleSync();
  }

  void _unregister(String id, _CoverPreviewEntry entry) {
    _entries.remove(entry);
    _lastRatios.remove(entry);
    if (_entries.isEmpty) {
      _pollTimer?.cancel();
      _pollTimer = null;
      return;
    }
    _scheduleSync();
  }

  void _markFailed(String id) => _failedAt[id] = DateTime.now();

  bool _inCooldown(String id) {
    final at = _failedAt[id];
    return at != null &&
        DateTime.now().difference(at) < kCoverPreviewFailCooldown;
  }

  void _sync() {
    if (_entries.isEmpty) return;
    // 听书/正式播放压制期：250ms 轮询不再逐卡扫几何位置
    // （听书页盖住首页时几十张卡每秒扫 4 遍唤醒 Dart），
    // 只把 wanted 全收回停播；压制解除预算通知会再同步。
    if (PreviewPlayerBudget.instance.listeningActive.value > 0 ||
        PreviewPlayerBudget.instance.formalActive.value > 0) {
      for (final entry in _entries.keys) {
        entry.setWanted(false);
      }
      return;
    }
    final now = DateTime.now();
    final candidates = <_CoverPreviewEntry, ({double ratio, Duration dwell})>{};
    // 滚动门：任一卡可见比例还在明显变化 = 列表在动。动的时候
    // 不新起播（慢滑时卡停留够 600ms 照样起播、滑出又销毁，
    // 取流+解码器反复建拆抢主线程与带宽，滑动发涩）；已在播的
    // 不停（停/起 churn 更贵），滚出门槛的照常收回。停稳一轮
    // 轮询（≤250ms）后按停留时长正常挑，观感不迟。
    var moving = false;
    for (final entry in _entries.entries) {
      final ratio = entry.key.visibleRatio();
      final last = _lastRatios[entry.key];
      if (last != null && (ratio - last).abs() > 0.03) moving = true;
      _lastRatios[entry.key] = ratio;
      entry.key.noteRatio(ratio, now);
      // 冷却中的卡不进候选：旧实现先挑后滤，取流失败的头几张
      // 占着名额冷却 5 分钟，后面的卡永远轮不到，整屏静止。
      if (_inCooldown(entry.value)) continue;
      candidates[entry.key] = (ratio: ratio, dwell: entry.key.dwell(now));
    }
    final picked = moving
        // 滚动中也封顶：预算收紧（正式播放/内存降档）时超额
        // 立即收回，旧口径全部 wanted 保留可超上限。
        ? (candidates.entries
                  .where(
                    (entry) =>
                        entry.key.wanted &&
                        entry.value.ratio >= kCoverPreviewMinRatio,
                  )
                  .toList()
                ..sort((a, b) => b.value.ratio.compareTo(a.value.ratio)))
              .take(PreviewPlayerBudget.instance.coverCap)
              .map((entry) => entry.key)
              .toSet()
        : coverPreviewPicked(
            candidates: candidates,
            cap: PreviewPlayerBudget.instance.coverCap,
          ).toSet();
    for (final entry in _entries.keys) {
      entry.setWanted(picked.contains(entry));
    }
  }

  @visibleForTesting
  void resetForTest() {
    _entries.clear();
    _failedAt.clear();
    _lastRatios.clear();
    _syncScheduled = false;
    _pollTimer?.cancel();
    _pollTimer = null;
  }
}

abstract class _CoverPreviewEntry {
  bool get wanted;
  double visibleRatio();
  void noteRatio(double ratio, DateTime now);
  Duration dwell(DateTime now);
  void setWanted(bool wanted);
}

/// 封面预览层：叠在封面图上，协调器给名额时卡内静音播片头
/// （30 秒回卷循环，2026-12-12 用户令由 10 秒加长），滚出/离页/切后台/关开关立即停播释放，
/// 取流失败留封面并进冷却。成人卡同样预览（门禁在进区层）。
class CoverPreviewLayer extends StatefulWidget {
  const CoverPreviewLayer({
    super.key,
    required this.previewId,
    required this.resolve,
  });

  /// 全局唯一 id（站+作品），协调与失败冷却按它记账。
  final String previewId;
  final CoverPreviewResolver resolve;

  @override
  State<CoverPreviewLayer> createState() => _CoverPreviewLayerState();
}

class _CoverPreviewLayerState extends State<CoverPreviewLayer>
    with WidgetsBindingObserver
    implements _CoverPreviewEntry {
  NativePlayer? _player;
  Timer? _loopTimer;
  bool _resolving = false;
  bool _wanted = false;
  bool _appActive = true;
  int _generation = 0;
  DateTime? _visibleSince;
  bool _disposed = false;

  /// didChangeDependencies 里缓存：协调器同步可能发生在别的卡
  /// dispose 途中，此时对卸载中元素查祖先（TickerMode/MediaQuery）
  /// 会抛 deactivated ancestor 断言，visibleRatio 不许现查。
  bool _tickerEnabled = true;
  bool _routeCurrent = true;
  bool _active = true;
  Size _viewportSize = Size.zero;

  bool get _enabled =>
      FilmStripPreviewPreferences.instance.loaded &&
      FilmStripPreviewPreferences.instance.enabled.value;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FilmStripPreviewPreferences.instance.load().then((_) {
      if (mounted) CoverPreviewCoordinator.instance._scheduleSync();
    });
    FilmStripPreviewPreferences.instance.enabled.addListener(_onSwitch);
    PreviewPlayerBudget.instance.heroActive.addListener(_onBudget);
    PreviewPlayerBudget.instance.filmStripActive.addListener(_onBudget);
    PreviewPlayerBudget.instance.formalActive.addListener(_onBudget);
    PreviewPlayerBudget.instance.listeningActive.addListener(_onBudget);
    PreviewPlayerBudget.instance.pressureReduced.addListener(_onBudget);
    CoverPreviewCoordinator.instance._register(widget.previewId, this);
  }

  @override
  void didUpdateWidget(CoverPreviewLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.previewId != widget.previewId) {
      CoverPreviewCoordinator.instance._unregister(oldWidget.previewId, this);
      _stop();
      _visibleSince = null;
      CoverPreviewCoordinator.instance._register(widget.previewId, this);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appActive = state == AppLifecycleState.resumed;
    if (!_appActive) {
      _stop();
    } else {
      CoverPreviewCoordinator.instance._scheduleSync();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    // 详情页压在列表上时几何位置仍在视口内，旧口径预览在
    // 详情底下继续播、与正式播放器叠解码器（闪退反馈）。
    // 路由非当前即停播；ModalRoute 依赖变化会回调这里。
    _routeCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    _viewportSize = MediaQuery.sizeOf(context);
    if (!_tickerEnabled || !_routeCurrent) {
      _stop();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) CoverPreviewCoordinator.instance._scheduleSync();
      });
    }
  }

  @override
  void deactivate() {
    // 元素转 inactive 后 findRenderObject/查祖先都抛断言，
    // 协调器同步（别的卡 dispose 触发）必须跳过本卡。
    _active = false;
    _stop();
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _active = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) CoverPreviewCoordinator.instance._scheduleSync();
    });
  }

  @override
  void didHaveMemoryPressure() {
    // 系统内存预警：立即释放本卡解码器并让预算降档，
    // 不等系统查杀（闲置不久闪退的一环）。
    PreviewPlayerBudget.instance.noteMemoryPressure();
    _stop();
  }

  void _onSwitch() {
    if (!_enabled) _stop();
    CoverPreviewCoordinator.instance._scheduleSync();
  }

  void _onBudget() => CoverPreviewCoordinator.instance._scheduleSync();

  @override
  bool get wanted => _wanted;

  @override
  double visibleRatio() {
    if (!mounted ||
        _disposed ||
        !_active ||
        !_enabled ||
        !_appActive ||
        !_routeCurrent) {
      return 0;
    }
    if (!_tickerEnabled) return 0;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !box.hasSize || box.size.isEmpty) {
      return 0;
    }
    final topLeft = box.localToGlobal(Offset.zero);
    final rect = topLeft & box.size;
    final viewport = Offset.zero & _viewportSize;
    final visible = rect.intersect(viewport);
    if (visible.isEmpty) return 0;
    return (visible.width * visible.height) / (rect.width * rect.height);
  }

  @override
  void noteRatio(double ratio, DateTime now) {
    if (ratio >= kCoverPreviewMinRatio) {
      _visibleSince ??= now;
    } else {
      _visibleSince = null;
    }
  }

  @override
  Duration dwell(DateTime now) =>
      _visibleSince == null ? Duration.zero : now.difference(_visibleSince!);

  @override
  void setWanted(bool wanted) {
    if (wanted == _wanted && (wanted || _player == null)) return;
    _wanted = wanted;
    if (wanted) {
      if (_player == null && !_resolving) unawaited(_start());
    } else {
      _stop();
    }
  }

  Future<void> _start() async {
    final generation = ++_generation;
    _resolving = true;
    try {
      final source = await widget.resolve().timeout(kFilmStripResolveTimeout);
      if (!mounted || generation != _generation || !_wanted) return;
      if (source == null || source.url.isEmpty) {
        CoverPreviewCoordinator.instance._markFailed(widget.previewId);
        return;
      }
      // 建播错峰：6 部不同一帧齐建解码器（内存峰值）。
      await PreviewPlayerBudget.instance.waitPreviewStartSlot();
      if (!mounted || generation != _generation || !_wanted) return;
      final player = NativePlayer(preview: true);
      _player = player;
      await player.create(source.url, source.keyHex);
      if (!mounted || generation != _generation || !_wanted) {
        _stop();
        return;
      }
      await player.setVolume(0);
      await player.play();
      // 回卷错峰：6 部同批起播旧口径 30 秒一波齐 seek 重拉
      // 分片；按 id 哈希错开 0–10 秒摊平。
      final loopOffset = Duration(
        seconds: widget.previewId.hashCode.abs() % 11,
      );
      _loopTimer = Timer(kFilmStripPreviewLoop + loopOffset, () {
        unawaited(player.seek(Duration.zero).catchError((_) {}));
        _loopTimer = Timer.periodic(kFilmStripPreviewLoop, (_) {
          unawaited(player.seek(Duration.zero).catchError((_) {}));
        });
      });
      if (mounted) setState(() {});
    } catch (_) {
      CoverPreviewCoordinator.instance._markFailed(widget.previewId);
      _stop();
    } finally {
      _resolving = false;
    }
  }

  void _stop() {
    _generation++;
    _loopTimer?.cancel();
    _loopTimer = null;
    final player = _player;
    _player = null;
    if (player != null) unawaited(player.dispose().catchError((_) {}));
    // 无播放器不用重建；deactivate 可能发生在 build 阶段，
    // 直接 setState 抛 markNeedsBuild during build，延到帧后。
    if (player != null && mounted && !_disposed && _active) {
      if (WidgetsBinding.instance.schedulerPhase ==
          SchedulerPhase.persistentCallbacks) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_disposed) setState(() {});
        });
      } else {
        setState(() {});
      }
    }
  }

  @override
  void dispose() {
    // 先置位：_unregister 触发协调器同步时本卡已在卸载，
    // visibleRatio/setState 不许再碰祖先与元素树。
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    FilmStripPreviewPreferences.instance.enabled.removeListener(_onSwitch);
    PreviewPlayerBudget.instance.heroActive.removeListener(_onBudget);
    PreviewPlayerBudget.instance.filmStripActive.removeListener(_onBudget);
    PreviewPlayerBudget.instance.formalActive.removeListener(_onBudget);
    PreviewPlayerBudget.instance.listeningActive.removeListener(_onBudget);
    PreviewPlayerBudget.instance.pressureReduced.removeListener(_onBudget);
    CoverPreviewCoordinator.instance._unregister(widget.previewId, this);
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final textureId = _player?.textureId;
    if (textureId == null) return const SizedBox.expand();
    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: 1,
        duration: const Duration(milliseconds: 350),
        child: FittedBox(
          fit: BoxFit.cover,
          clipBehavior: Clip.hardEdge,
          child: SizedBox(
            width: 160,
            height: 160 / _player!.displayAspectRatio,
            child: Texture(textureId: textureId),
          ),
        ),
      ),
    );
  }
}
