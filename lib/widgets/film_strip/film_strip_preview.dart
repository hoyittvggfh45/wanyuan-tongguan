import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../services/film_strip_preview_preferences.dart';
import '../../services/native_player.dart';
import '../../services/preview_player_budget.dart';
import '../series_detail/moyi_detail_theme.dart';

/// 胶片带一张卡的数据（影视区/演员库共用，来源各自适配）。
class FilmStripItem {
  const FilmStripItem({
    required this.id,
    required this.title,
    required this.cover,
    this.badge = '',
    this.coverHeaders = const {},
    this.subtitle = '',
  });

  final String id;
  final String title;
  final String cover;

  /// 海报左下角分类角标（截图「动画/奇幻」式），空不画。
  final String badge;
  final Map<String, String> coverHeaders;

  /// 标题下副行（如女优卡「约 N 部」），空不画。
  final String subtitle;
}

/// 预览取流结果：可直接交给 NativePlayer 的地址。
class FilmStripSource {
  const FilmStripSource(this.url, {this.keyHex = ''});
  final String url;
  final String keyHex;
}

typedef FilmStripResolver =
    Future<FilmStripSource?> Function(FilmStripItem item);

/// 同时预览播放的播放器上限（硬上限，超出可见卡保持海报）。
const int kFilmStripMaxConcurrent = 3;

/// 胶卷带整条高度（无副行）：上边距 2 + 卡区 176 + 间隔 6 +
/// 指示点 6 + 下边距 6。固定区（pinned header）extent 与占位带
/// 必须用这个值——旧口径写死 188 少了 14，指示点溢出压到下方
/// 分类胶囊行上遮挡文字（2026-12-09 用户截图报障）。
const double kFilmStripPreviewHeight = 196;

/// 每张卡预览片段时长：播满回卷到头继续（预告式循环）。
/// 2026-12-12 用户令：预览前 10 秒加到 30 秒（不做预告片区）。
const Duration kFilmStripPreviewLoop = Duration(seconds: 30);

/// 单卡取流超时：超时保持海报，不报错、不重试轰炸（本轮只试一次）。
/// 12 秒与各区取流预算对齐（演员库换线链总预算 8 秒、站点冷启详情
/// +取流常超 4 秒；旧 4 秒口径真机大面积超时只剩海报，2026-12-09
/// 用户令全区都要自动播放预览后统一放宽）。
const Duration kFilmStripResolveTimeout = Duration(seconds: 12);

/// 可见卡里挑哪几张预览播放（纯函数，可单测）：
/// 按可见比例降序取前 [maxConcurrent] 张，可见比例不足 0.6 的不播。
List<int> filmStripPlayingIndexes({
  required double offset,
  required double viewportWidth,
  required double cardExtent,
  required int itemCount,
  int maxConcurrent = kFilmStripMaxConcurrent,
}) {
  if (itemCount <= 0 || cardExtent <= 0 || viewportWidth <= 0) return const [];
  final scored = <(int, double)>[];
  final first = (offset / cardExtent).floor();
  final last = ((offset + viewportWidth) / cardExtent).ceil();
  for (var i = first; i <= last; i++) {
    final start = i * cardExtent;
    final visible =
        (start + cardExtent).clamp(offset, offset + viewportWidth) -
        start.clamp(offset, offset + viewportWidth);
    final ratio = visible / cardExtent;
    if (ratio >= 0.6) scored.add((i % itemCount, ratio));
  }
  scored.sort((a, b) => b.$2.compareTo(a.$2));
  final picked = <int>[];
  for (final (index, _) in scored) {
    if (!picked.contains(index)) picked.add(index);
    if (picked.length >= maxConcurrent) break;
  }
  return picked;
}

/// marquee 推进一帧后的 offset（纯函数）：到尾回卷到等价位置无缝续滚。
double filmStripAdvanceOffset({
  required double offset,
  required double deltaPx,
  required double loopWidth,
}) {
  if (loopWidth <= 0) return offset;
  var next = offset + deltaPx;
  // 列表画了 3 份、起始在中间份；越过中间份两端就回卷一份宽。
  while (next >= loopWidth * 2) {
    next -= loopWidth;
  }
  while (next < loopWidth) {
    next += loopWidth;
  }
  return next;
}

/// 分类导航正上方的胶片轮播带（影视区/演员库共用一套）：
/// 竖版海报卡一排 + 标题 + 分类角标 + 圆点指示，整条从右到左
/// 自动滚动（marquee 匀速，手指可拖、松手恢复）；可见卡静音
/// 预览播放动起来（并发 ≤3，超出保持海报，滚动接力起播），
/// 取流失败保持海报不报错。点卡进详情（调用方 [onTap]，进详情
/// 前本组件先停播释放，不双播）。
///
/// 开关关（[FilmStripPreviewPreferences]）：静态海报带，不自动
/// 滚动、不取流，可手拖。无数据整条隐藏不占位。
class FilmStripPreview extends StatefulWidget {
  const FilmStripPreview({
    super.key,
    required this.items,
    required this.resolve,
    required this.onTap,
    this.previewAllowed = true,
    this.scrollWithoutPreview = false,
    this.coverBuilder,
  });

  final List<FilmStripItem> items;
  final FilmStripResolver resolve;
  final void Function(FilmStripItem item) onTap;

  /// 成人门禁等外部判据：false 时不预览（滚动见下）。
  final bool previewAllowed;

  /// 无预览也自动滚动（女优头像卡：静态头像 marquee 滚动，
  /// 不取流不播视频；预览开关关时同样滚动）。
  final bool scrollWithoutPreview;

  /// 自定义卡面（如女优头像走多地址兜底入口），null 走默认
  /// Image.network(cover)。
  final Widget Function(FilmStripItem item)? coverBuilder;

  @override
  State<FilmStripPreview> createState() => _FilmStripPreviewState();
}

class _FilmStripPreviewState extends State<FilmStripPreview>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  static const _cardWidth = 104.0;
  static const _cardGap = 10.0;
  static const _extent = _cardWidth + _cardGap;
  static const _speedPxPerSecond = 28.0;

  final _scroll = ScrollController();
  Ticker? _ticker;
  Duration _lastTick = Duration.zero;
  bool _dragging = false;
  Timer? _resumeTimer;
  bool _appActive = true;
  bool _tickerEnabled = true;
  bool _routeCurrent = true;

  /// 正在预览的卡（下标 → 播放器），硬上限 kFilmStripMaxConcurrent。
  final _players = <int, NativePlayer>{};
  final _resolving = <int>{};
  final _failed = <int>{};
  final _loopTimers = <int, Timer>{};
  int _generation = 0;

  bool get _enabled =>
      FilmStripPreviewPreferences.instance.loaded &&
      FilmStripPreviewPreferences.instance.enabled.value &&
      widget.previewAllowed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FilmStripPreviewPreferences.instance.load().then((_) {
      if (mounted) {
        setState(() {});
        _syncPlayers();
      }
    });
    FilmStripPreviewPreferences.instance.enabled.addListener(_onSwitch);
    PreviewPlayerBudget.instance.heroActive.addListener(_onBudget);
    PreviewPlayerBudget.instance.formalActive.addListener(_onBudget);
    PreviewPlayerBudget.instance.listeningActive.addListener(_onBudget);
    PreviewPlayerBudget.instance.pressureReduced.addListener(_onBudget);
    _ticker = createTicker(_onTick)..start();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients && widget.items.isNotEmpty) {
        _scroll.jumpTo(_extent * widget.items.length);
      }
      _syncPlayers();
    });
  }

  @override
  void didUpdateWidget(FilmStripPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldId = oldWidget.items.firstOrNull?.id;
    final newId = widget.items.firstOrNull?.id;
    if (oldId != newId || oldWidget.items.length != widget.items.length) {
      _stopAll();
      _failed.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scroll.hasClients && widget.items.isNotEmpty) {
          _scroll.jumpTo(_extent * widget.items.length);
        }
        _syncPlayers();
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appActive = state == AppLifecycleState.resumed;
    if (!_appActive) {
      _stopAll();
    } else {
      _syncPlayers();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    _routeCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    // 切 tab/进详情后本带不可见：立即停播释放解码器，
    // 不在后台与正式播放器叠播（2026-12-22 闪退反馈；
    // 旧实现只在切回时补同步、切走不停）。
    if (!_tickerEnabled || !_routeCurrent) {
      _stopAll();
      return;
    }
    // 切 tab 回来 TickerMode 重新启用：立即补同步预览，
    // 不等 marquee 下一帧（ticker 本身也被 TickerMode 暂停）。
    if (_tickerEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncPlayers();
      });
    }
  }

  /// hero 占名额时胶片带上限相应减少（合并计有上限，且给
  /// 列表封面预留名额），超出的预览立即释放。
  void _onBudget() {
    final cap = PreviewPlayerBudget.instance.filmStripCapFor(this);
    while (_players.length > cap) {
      _release(_players.keys.last);
    }
    _syncPlayers();
  }

  @override
  void didHaveMemoryPressure() {
    PreviewPlayerBudget.instance.noteMemoryPressure();
    _stopAll();
  }

  void _onSwitch() {
    if (!_enabled) _stopAll();
    if (mounted) setState(() {});
  }

  void _onTick(Duration elapsed) {
    final dt = elapsed - _lastTick;
    _lastTick = elapsed;
    if ((!_enabled && !widget.scrollWithoutPreview) ||
        _dragging ||
        !_appActive ||
        !_tickerEnabled ||
        !_routeCurrent ||
        !_scroll.hasClients) {
      return;
    }
    if (widget.items.length < 2) {
      // 单卡不滚动也要预览（旧口径直接 return，单卡永不播）。
      _syncPlayers();
      return;
    }
    final loopWidth = _extent * widget.items.length;
    final next = filmStripAdvanceOffset(
      offset: _scroll.offset,
      deltaPx: _speedPxPerSecond * dt.inMilliseconds / 1000,
      loopWidth: loopWidth,
    );
    _scroll.jumpTo(next);
    _syncPlayers();
  }

  void _syncPlayers() {
    if (!_enabled ||
        !_appActive ||
        !_tickerEnabled ||
        !_routeCurrent ||
        !_scroll.hasClients) {
      return;
    }
    final viewport = _scroll.position.viewportDimension;
    final want = filmStripPlayingIndexes(
      offset: _scroll.offset,
      viewportWidth: viewport,
      cardExtent: _extent,
      itemCount: widget.items.length,
      maxConcurrent: PreviewPlayerBudget.instance.filmStripCapFor(this),
    ).toSet();
    for (final index in _players.keys.toList()) {
      if (!want.contains(index)) _release(index);
    }
    // 取流失败的卡滚出可见区后清失败标记：下一圈回来再试
    // 一次（失败跳过不卡死，瞬时超时不永久只剩海报）。
    _failed.removeWhere((index) => !want.contains(index));
    for (final index in want) {
      if (_players.containsKey(index) ||
          _resolving.contains(index) ||
          _failed.contains(index)) {
        continue;
      }
      if (_players.length + _resolving.length >=
          PreviewPlayerBudget.instance.filmStripCapFor(this)) {
        break;
      }
      unawaited(_startPreview(index));
    }
  }

  Future<void> _startPreview(int index) async {
    final generation = _generation;
    _resolving.add(index);
    _reportActive();
    try {
      final source = await widget
          .resolve(widget.items[index])
          .timeout(kFilmStripResolveTimeout);
      if (!mounted || generation != _generation || source == null) {
        if (source == null) _failed.add(index);
        return;
      }
      await PreviewPlayerBudget.instance.waitPreviewStartSlot();
      // 取流/排队期间预算可能已收紧（正式播放/降档/切页）：
      // 建播前复查名额，超额不建。
      if (!mounted ||
          generation != _generation ||
          !_tickerEnabled ||
          !_routeCurrent ||
          _players.length >=
              PreviewPlayerBudget.instance.filmStripCapFor(this)) {
        return;
      }
      final player = NativePlayer(preview: true);
      _players[index] = player;
      await player.create(source.url, source.keyHex);
      if (!mounted || generation != _generation) {
        _release(index);
        return;
      }
      await player.setVolume(0);
      await player.play();
      _loopTimers[index] = Timer(
        kFilmStripPreviewLoop + Duration(seconds: index % 7),
        () {
          unawaited(player.seek(Duration.zero).catchError((_) {}));
          _loopTimers[index] = Timer.periodic(kFilmStripPreviewLoop, (_) {
            unawaited(player.seek(Duration.zero).catchError((_) {}));
          });
        },
      );
      _reportActive();
      if (mounted) setState(() {});
    } catch (_) {
      _failed.add(index);
      _release(index);
    } finally {
      _resolving.remove(index);
      _reportActive();
    }
  }

  /// 按实例上报在播+取流中数量，预算聚合多条带总数；
  /// 取流中也计数，防多带同时取流超上限挤掉封面预留。
  void _reportActive() {
    PreviewPlayerBudget.instance.setFilmStripActiveFor(
      this,
      _players.length + _resolving.length,
    );
  }

  void _release(int index) {
    _loopTimers.remove(index)?.cancel();
    final player = _players.remove(index);
    _reportActive();
    if (player != null) unawaited(player.dispose().catchError((_) {}));
    if (mounted) setState(() {});
  }

  void _stopAll() {
    _generation++;
    for (final index in _players.keys.toList()) {
      _release(index);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    FilmStripPreviewPreferences.instance.enabled.removeListener(_onSwitch);
    PreviewPlayerBudget.instance.heroActive.removeListener(_onBudget);
    PreviewPlayerBudget.instance.formalActive.removeListener(_onBudget);
    PreviewPlayerBudget.instance.listeningActive.removeListener(_onBudget);
    PreviewPlayerBudget.instance.pressureReduced.removeListener(_onBudget);
    _ticker?.dispose();
    _resumeTimer?.cancel();
    _stopAll();
    PreviewPlayerBudget.instance.setFilmStripActiveFor(this, 0);
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.items;
    if (items.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            scheme.surfaceContainerHighest.withValues(alpha: .55),
            scheme.surface.withValues(alpha: .0),
          ],
        ),
      ),
      padding: const EdgeInsets.only(top: 2, bottom: 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: items.any((item) => item.subtitle.isNotEmpty) ? 194 : 176,
            child: NotificationListener<ScrollNotification>(
              onNotification: (n) {
                if (n is ScrollStartNotification && n.dragDetails != null) {
                  _dragging = true;
                  _resumeTimer?.cancel();
                } else if (n is ScrollEndNotification) {
                  _resumeTimer?.cancel();
                  _resumeTimer = Timer(const Duration(seconds: 2), () {
                    _dragging = false;
                  });
                  _syncPlayers();
                }
                return false;
              },
              child: ListView.builder(
                controller: _scroll,
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                itemCount: items.length * 3,
                itemBuilder: (context, i) {
                  final index = i % items.length;
                  return Padding(
                    padding: const EdgeInsets.only(right: _cardGap),
                    child: _card(items[index], index),
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: 6),
          _dots(scheme),
        ],
      ),
    );
  }

  Widget _dots(ColorScheme scheme) {
    final count = widget.items.length;
    var current = 0;
    if (_scroll.hasClients && count > 0) {
      current = ((_scroll.offset + _extent / 2) / _extent).floor() % count;
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < count; i++)
          Container(
            width: i == current ? 14 : 6,
            height: 6,
            margin: const EdgeInsets.symmetric(horizontal: 2.5),
            decoration: BoxDecoration(
              color: i == current
                  ? const Color(0xFFFFC531)
                  : scheme.onSurface.withValues(alpha: .35),
              borderRadius: BorderRadius.circular(3),
            ),
          ),
      ],
    );
  }

  Widget _card(FilmStripItem item, int index) {
    final player = _players[index];
    final textureId = player?.textureId;
    return GestureDetector(
      onTap: () {
        _stopAll();
        widget.onTap(item);
      },
      child: SizedBox(
        width: _cardWidth,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: _cardWidth,
                height: 146,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (widget.coverBuilder != null)
                      widget.coverBuilder!(item)
                    else if (item.cover.isNotEmpty)
                      Image.network(
                        item.cover,
                        headers: item.coverHeaders.isEmpty
                            ? null
                            : item.coverHeaders,
                        fit: BoxFit.cover,
                        cacheWidth:
                            (_cardWidth *
                                    MediaQuery.devicePixelRatioOf(context))
                                .ceil(),
                        gaplessPlayback: true,
                        errorBuilder: (_, _, _) =>
                            const ColoredBox(color: Color(0xFF2A2F3A)),
                      )
                    else
                      const ColoredBox(color: Color(0xFF2A2F3A)),
                    if (textureId != null)
                      AnimatedOpacity(
                        opacity: 1,
                        duration: const Duration(milliseconds: 350),
                        child: FittedBox(
                          fit: BoxFit.cover,
                          clipBehavior: Clip.hardEdge,
                          child: SizedBox(
                            width: 160,
                            height: 160 / player!.displayAspectRatio,
                            child: Texture(textureId: textureId),
                          ),
                        ),
                      ),
                    if (item.badge.isNotEmpty)
                      Positioned(
                        left: 6,
                        bottom: 5,
                        child: Text(
                          item.badge,
                          maxLines: 1,
                          style: const TextStyle(
                            color: Color(0xFFFFD54F),
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            shadows: [
                              Shadow(color: Colors.black87, blurRadius: 4),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              item.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              // 深紫底上标题走主题正文字色，不用默认深色字
              // （2026-12-21 用户截图女优列表名字看不见）。
              style: TextStyle(fontSize: 13, color: moyiInkNow),
            ),
            if (item.subtitle.isNotEmpty)
              Text(
                item.subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 11, color: moyiMutedNow),
              ),
          ],
        ),
      ),
    );
  }
}
