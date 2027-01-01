import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../models/media_item.dart';
import '../../services/film_strip_preview_preferences.dart';
import '../../services/app_log.dart';
import '../../services/native_player.dart';
import '../../services/preview_player_budget.dart';
import '../film_strip/film_strip_preview.dart' show FilmStripSource;
import '../film_strip/hourly_rotation.dart';
import 'home_media_card.dart';
import 'home_moyi_style.dart';

/// 魔蚁式大轮播的选片口径（对照魔蚁 neon 首页的 `_featured`）：
/// 有封面的优先、最多 6 张；一张有封面的都没有时退回前 6 张
/// （封面由 [StoryCover] 的几何占位兜底，整区不因此消失）。
List<MediaItem> moyiCarouselItems(List<MediaItem> items, {int max = 6}) {
  // 只许视频类进轮播（2026-12-09 用户令）：小说/漫画/听书一律不进，
  // 无视频数据时返回空、轮播整区隐藏，不拿书凑。
  final videos = [
    for (final item in items)
      if (isVideoKind(item.kind)) item,
  ];
  final withCover = [
    for (final item in videos)
      if (item.cover.trim().isNotEmpty) item,
  ];
  final picked = withCover.isEmpty ? videos : withCover;
  return picked.take(max).toList();
}

/// 首页轮播数据源：短剧区 + 影视区混合、每小时轮换一批
/// （2026-12-09 用户令，与演员库/影视区胶卷带同口径）。
/// 只视频、按标题去重、封面优先，小时取样后取 [max] 张。
List<MediaItem> moyiHeroMixedItems({
  required List<MediaItem> drama,
  required List<MediaItem> film,
  DateTime? now,
  int max = 6,
}) {
  final seen = <String>{};
  final merged = <MediaItem>[];
  for (final item in [...drama, ...film]) {
    if (!isVideoKind(item.kind)) continue;
    if (!seen.add(item.title.trim())) continue;
    merged.add(item);
  }
  final sampled = hourlySample(merged, merged.length, now: now, salt: 'hero');
  return moyiCarouselItems(sampled, max: max);
}

/// hero 预览状态机（纯逻辑口径，widget 按此驱动）：
/// idle 海报 → resolving 取流 → playing 静音播 30 秒 → 推进下一张；
/// resolving/playing 失败或超时 → failed 海报并恢复 5 秒自动翻页。
enum HeroPreviewPhase { idle, resolving, playing, failed }

/// 预览播满后推进到哪一页（单张时原地回卷重播）。
int heroPreviewNextPage(int page, int count) =>
    count <= 1 ? page : (page + 1) % count;

const Duration kHeroPreviewSettle = Duration(milliseconds: 600);

/// 轮播预览时长（2026-12-12 用户令 10 秒→30 秒，与列表预览同口径）。
const Duration kHeroPreviewPlay = Duration(seconds: 30);
const Duration kHeroAutoAdvance = Duration(seconds: 5);

/// hero 取流超时：轮播条目来自随机冷站（短剧+影视混合），详情→第一集
/// →playerContent 全链冷启远超胶片带 4 秒口径（胶片带是当前站热链）。
/// 12.71 真机不播定根之一：4 秒全超时→每张 failed→只翻海报。
const Duration kHeroPreviewResolveTimeout = Duration(seconds: 15);

/// 取流失败后跳下一张的间隔（不卡在海报上等 5 秒翻页）。
const Duration kHeroPreviewFailAdvance = Duration(milliseconds: 800);

/// hero 预览播放器抽象（真机走 NativePlayer 预览模式，测试注入假的）。
abstract interface class HeroPreviewPlayer {
  int? get textureId;
  double get displayAspectRatio;
  Future<void> create(String url, String keyHex);
  Future<void> setVolume(double volume);
  Future<void> play();
  Future<void> seek(Duration position);
  Future<void> dispose();
}

class _NativeHeroPreviewPlayer implements HeroPreviewPlayer {
  final NativePlayer _player = NativePlayer(preview: true);
  @override
  int? get textureId => _player.textureId;
  @override
  double get displayAspectRatio => _player.displayAspectRatio;
  @override
  Future<void> create(String url, String keyHex) => _player.create(url, keyHex);
  @override
  Future<void> setVolume(double volume) => _player.setVolume(volume);
  @override
  Future<void> play() => _player.play();
  @override
  Future<void> seek(Duration position) => _player.seek(position);
  @override
  Future<void> dispose() => _player.dispose();
}

typedef HeroPreviewResolver = Future<FilmStripSource?> Function(MediaItem item);
typedef HeroPreviewPlayerFactory = HeroPreviewPlayer Function();

/// 魔蚁式大轮播：居中大卡、左右露出相邻卡片边缘、圆点指示器，
/// 卡片底部只留标题 + 分类标签小字（2026-12-09 用户令删「马上看」
/// 按钮与遮罩面板），整卡点击进当前 hero 的详情页内播（[onOpen]）。
///
/// 结构对照魔蚁 neon 首页：`PageView(viewportFraction: .68)`、
/// 5 秒自动翻页、未选中卡缩放 .88 + 透明度 .55。
class MoyiHeroCarousel extends StatefulWidget {
  final List<MediaItem> items;
  final void Function(MediaItem item) onOpen;

  /// 当前项静音预览取流（详情→第一集→playerContent 既有链）；
  /// null 或返回 null 时保持海报、按 5 秒节奏自动翻页。
  final HeroPreviewResolver? resolvePreview;

  /// 成人门禁等外部判据：false 时只翻海报不预览。
  final bool previewAllowed;
  final HeroPreviewPlayerFactory? playerFactory;

  /// 大轮播（实验版首页）：卡宽占视口 86%，正式版默认 68% 不变。
  final bool large;

  const MoyiHeroCarousel({
    super.key,
    required this.items,
    required this.onOpen,
    this.resolvePreview,
    this.previewAllowed = true,
    this.playerFactory,
    this.large = false,
  });

  @override
  State<MoyiHeroCarousel> createState() => _MoyiHeroCarouselState();
}

class _MoyiHeroCarouselState extends State<MoyiHeroCarousel>
    with WidgetsBindingObserver {
  late final PageController _pages = PageController(
    viewportFraction: widget.large ? 0.86 : 0.68,
  );
  Timer? _timer;
  Timer? _settleTimer;
  Timer? _playTimer;
  int _page = 0;
  HeroPreviewPhase _phase = HeroPreviewPhase.idle;
  HeroPreviewPlayer? _player;
  int _generation = 0;
  bool _appActive = true;
  bool _routeCurrent = true;
  bool _disposing = false;

  /// 已解析取流缓存（源+条目 → 地址）：切张/回卷不重复冷启取流，
  /// 播放当前项时预取下一张，切过去直接播。
  final Map<String, FilmStripSource> _sourceCache = {};

  /// 在飞取流共享：预解析与当前张起播撞同一条时共用一程，不对同一
  /// 冷站并发发两条详情→取流链互相排队拖超时（真机预览不播定根之一）。
  final Map<String, Future<FilmStripSource?>> _inflight = {};

  /// 本轮取流已失败的条目：预解析不再重试，失败跳张时绕开。
  final Set<String> _resolveFailed = {};

  bool get _previewEnabled =>
      widget.resolvePreview != null &&
      widget.previewAllowed &&
      FilmStripPreviewPreferences.instance.loaded &&
      FilmStripPreviewPreferences.instance.enabled.value;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FilmStripPreviewPreferences.instance.load().then((_) {
      if (mounted) {
        _schedulePreview();
        _preResolveAll();
      }
    });
    FilmStripPreviewPreferences.instance.enabled.addListener(_onSwitch);
    PreviewPlayerBudget.instance.formalActive.addListener(_onBudget);
    PreviewPlayerBudget.instance.listeningActive.addListener(_onBudget);
    PreviewPlayerBudget.instance.pressureReduced.addListener(_onBudget);
    _armTimer();
    _schedulePreview();
  }

  @override
  void didUpdateWidget(MoyiHeroCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldId = oldWidget.items.firstOrNull?.id;
    final newId = widget.items.firstOrNull?.id;
    if (oldId != newId && _pages.hasClients) {
      _stopPreview();
      _pages.jumpToPage(0);
      _page = 0;
      _resolveFailed.clear();
      _schedulePreview();
      _preResolveAll();
    } else if (_phase == HeroPreviewPhase.idle &&
        _player == null &&
        !(_settleTimer?.isActive ?? false)) {
      // 父级重建兜底：预览没在跑也没排队时补排，不靠一次性定时器。
      _schedulePreview();
    }
    _armTimer();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 切 tab 后 TickerMode 关闭：立即停播，不在后台偷播；
    // 切回来重新启用时必须重新排预览——initState 时若页面在
    // IndexedStack 后台建成，一次性 settle 定时器已空转掉，
    // 不补排就永远只翻海报（12.71 真机不播定根之二）。
    _routeCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    if (!TickerMode.valuesOf(context).enabled || !_routeCurrent) {
      _stopPreview();
    } else if (_phase == HeroPreviewPhase.idle ||
        _phase == HeroPreviewPhase.failed) {
      _schedulePreview();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appActive = state == AppLifecycleState.resumed;
    if (!_appActive) {
      _stopPreview();
    } else {
      _schedulePreview();
    }
  }

  void _onBudget() {
    // 正式播放器在场或内存预警降档：hero 预览立即让路停播。
    if (PreviewPlayerBudget.instance.formalActive.value > 0 ||
        PreviewPlayerBudget.instance.listeningActive.value > 0 ||
        PreviewPlayerBudget.instance.pressureReduced.value) {
      _stopPreview();
    }
  }

  @override
  void didHaveMemoryPressure() {
    PreviewPlayerBudget.instance.noteMemoryPressure();
    _stopPreview();
  }

  void _onSwitch() {
    if (!_previewEnabled) {
      _stopPreview();
      _armTimer();
    } else {
      _schedulePreview();
    }
    if (mounted) setState(() {});
  }

  /// 5 秒自动翻页：预览取流/播放期间暂停（不 arm）。
  void _armTimer() {
    if (_phase == HeroPreviewPhase.resolving ||
        _phase == HeroPreviewPhase.playing) {
      _timer?.cancel();
      return;
    }
    // 父级高频重建会反复 didUpdateWidget→_armTimer，每次重置 5 秒
    // 定时器会让自动翻页永远等不到点；已在跑就不重置。
    if (_timer?.isActive ?? false) return;
    if (widget.items.length < 2) return;
    _timer = Timer.periodic(kHeroAutoAdvance, (_) {
      if (!mounted ||
          !_pages.hasClients ||
          !TickerMode.valuesOf(context).enabled) {
        return;
      }
      _advance();
    });
  }

  void _advance() =>
      _advanceTo(heroPreviewNextPage(_page, widget.items.length));

  void _advanceTo(int next) {
    if (next == _page || !_pages.hasClients) return;
    _pages.animateToPage(
      next,
      duration: const Duration(milliseconds: 520),
      curve: Curves.easeOutCubic,
    );
  }

  /// 失败后跳哪张：环形找已缓存地址的优先，其次未失败的；都没有
  /// 返回 null（整轮全失败，退回海报翻页，失败集清掉下一轮再试）。
  int? _nextPlayablePage() {
    final count = widget.items.length;
    if (count <= 1) return null;
    int? firstUnfailed;
    for (var step = 1; step < count; step++) {
      final index = (_page + step) % count;
      final key = _cacheKey(widget.items[index]);
      if (_sourceCache.containsKey(key)) return index;
      if (firstUnfailed == null && !_resolveFailed.contains(key)) {
        firstUnfailed = index;
      }
    }
    return firstUnfailed;
  }

  /// 当前项停稳后才取流预览（滑页动画/手势中不抢跑）。
  void _schedulePreview() {
    // 已排队就不重置停稳计时：didChangeDependencies/父级重建高频
    // 触发时反复 cancel+重排会让预览永远起不来。切页/停播路径
    // 先 _stopPreview 取消旧排队，再调这里排新的。
    if (_settleTimer?.isActive ?? false) return;
    if (!_previewEnabled || widget.items.isEmpty) return;
    _settleTimer = Timer(kHeroPreviewSettle, () {
      if (mounted && _appActive) unawaited(_startPreview());
    });
  }

  String _cacheKey(MediaItem item) =>
      '${item.source}|${item.seriesId ?? item.id}';

  Future<FilmStripSource?> _resolveCached(MediaItem item) {
    final key = _cacheKey(item);
    final cached = _sourceCache[key];
    if (cached != null) return Future.value(cached);
    final flying = _inflight[key];
    if (flying != null) return flying;
    final future = () async {
      try {
        final source = await widget.resolvePreview!(item).timeout(
          kHeroPreviewResolveTimeout,
        );
        if (source != null) {
          _sourceCache[key] = source;
          _resolveFailed.remove(key);
        } else {
          _resolveFailed.add(key);
          AppLog.d('hero-preview', 'resolve null ${item.source} ${item.title}');
        }
        return source;
      } catch (e) {
        _resolveFailed.add(key);
        AppLog.d(
          'hero-preview',
          'resolve fail ${item.source} ${item.title}: $e',
        );
        rethrow;
      } finally {
        _inflight.remove(key);
      }
    }();
    _inflight[key] = future;
    return future;
  }

  /// 后台顺序预解析全部轮播条目取流：条目来自随机冷站，当前张
  /// 冷启详情→第一集→取流常超 15 秒，逐张现取现播必然张张失败
  /// 只翻海报（真机不播主因）。顺序一程一程预取（不对冷站并发
  /// 轰炸），切到哪张哪张已有地址直接播；当前张优先由起播路径
  /// 自己取，预解析跳过在飞/已缓存/已失败。
  void _preResolveAll() {
    if (!_previewEnabled || widget.items.length < 2) return;
    unawaited(() async {
      for (final item in widget.items) {
        if (!mounted || _disposing || !_previewEnabled) return;
        final key = _cacheKey(item);
        if (_sourceCache.containsKey(key) ||
            _inflight.containsKey(key) ||
            _resolveFailed.contains(key)) {
          continue;
        }
        try {
          await _resolveCached(item);
        } catch (_) {
          // 已记失败集，继续下一张。
        }
      }
    }());
  }

  /// 播放当前项时继续后台预解析其余条目，切张直接播不等冷启。
  void _prefetchNext() => _preResolveAll();

  Future<void> _startPreview() async {
    if (!_previewEnabled ||
        widget.items.isEmpty ||
        _page >= widget.items.length ||
        _phase == HeroPreviewPhase.resolving ||
        _phase == HeroPreviewPhase.playing ||
        !_routeCurrent ||
        PreviewPlayerBudget.instance.formalActive.value > 0 ||
        PreviewPlayerBudget.instance.listeningActive.value > 0 ||
        !TickerMode.valuesOf(context).enabled) {
      return;
    }
    final generation = ++_generation;
    final item = widget.items[_page];
    // 取流期即占名额：旧口径建播时才占，取流期间胶片+封面
    // 已满，hero 建播瞬间成第 9 个解码器。
    PreviewPlayerBudget.instance.setHeroActive(true);
    setState(() => _phase = HeroPreviewPhase.resolving);
    _timer?.cancel();
    try {
      final source = await _resolveCached(item);
      if (!mounted || generation != _generation) return;
      if (source == null) return _failPreview();
      await PreviewPlayerBudget.instance.waitPreviewStartSlot();
      if (!mounted || generation != _generation) return;
      final player = widget.playerFactory?.call() ?? _NativeHeroPreviewPlayer();
      _player = player;
      PreviewPlayerBudget.instance.setHeroActive(true);
      await player.create(source.url, source.keyHex);
      if (!mounted || generation != _generation) return;
      await player.setVolume(0);
      await player.play();
      if (!mounted || generation != _generation) return;
      setState(() => _phase = HeroPreviewPhase.playing);
      _prefetchNext();
      _playTimer?.cancel();
      _playTimer = Timer(kHeroPreviewPlay, () {
        if (!mounted || generation != _generation) return;
        if (widget.items.length <= 1) {
          // 单张：停播后重新停稳预览（取流走缓存），等效回卷重播。
          _stopPreview();
          _schedulePreview();
        } else {
          _stopPreview();
          _advance();
        }
      });
    } catch (e) {
      AppLog.d('hero-preview', 'play fail ${item.source} ${item.title}: $e');
      if (mounted && generation == _generation) _failPreview();
    }
  }

  void _failPreview() {
    _releasePlayer();
    if (mounted) setState(() => _phase = HeroPreviewPhase.failed);
    // 失败跳下一张继续试（用户令：失败跳过不卡死）；整轮全失败才
    // 退回 5 秒海报翻页，避免死循环轰炸取流。
    // 下一张优先挑已预解析出地址的，其次没失败过的；全失败才退回
    // 海报翻页。盲跳下一张冷站只会连环超时。
    final target = _nextPlayablePage();
    if (target != null) {
      _playTimer?.cancel();
      _playTimer = Timer(kHeroPreviewFailAdvance, () {
        if (!mounted) return;
        _stopPreview();
        _advanceTo(target);
      });
    } else {
      _resolveFailed.clear();
      _armTimer();
    }
  }

  void _releasePlayer() {
    final player = _player;
    _player = null;
    PreviewPlayerBudget.instance.setHeroActive(false);
    if (player != null) unawaited(player.dispose().catchError((_) {}));
  }

  void _stopPreview({bool keepPhase = false}) {
    _generation++;
    PreviewPlayerBudget.instance.setHeroActive(false);
    _settleTimer?.cancel();
    _playTimer?.cancel();
    _releasePlayer();
    if (!keepPhase &&
        mounted &&
        !_disposing &&
        _phase != HeroPreviewPhase.idle) {
      setState(() => _phase = HeroPreviewPhase.idle);
    } else {
      _phase = HeroPreviewPhase.idle;
    }
  }

  void _open(MediaItem item) {
    _stopPreview();
    widget.onOpen(item);
  }

  @override
  void dispose() {
    _disposing = true;
    WidgetsBinding.instance.removeObserver(this);
    FilmStripPreviewPreferences.instance.enabled.removeListener(_onSwitch);
    PreviewPlayerBudget.instance.formalActive.removeListener(_onBudget);
    PreviewPlayerBudget.instance.listeningActive.removeListener(_onBudget);
    PreviewPlayerBudget.instance.pressureReduced.removeListener(_onBudget);
    _timer?.cancel();
    _stopPreview();
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.items;
    if (items.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        return Column(
          key: const ValueKey('moyi-hero'),
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              // 横向长方形 16:9（2026-12-09 用户令）：卡宽 = 视口宽×0.68，
              // 高按 16:9 反推另加上下内边距 16；标题小字压画面下沿，
              // 无面板无按钮（同日令删「马上看」）。
              height: (width * (widget.large ? 0.86 : 0.68) * 9 / 16 + 16)
                  .clamp(0.0, widget.large ? 420.0 : 340.0),
              child: PageView.builder(
                controller: _pages,
                itemCount: items.length,
                onPageChanged: (page) {
                  _stopPreview();
                  setState(() => _page = page);
                  _armTimer();
                  _schedulePreview();
                },
                itemBuilder: (context, index) =>
                    _heroCard(items[index], index == _page, width),
              ),
            ),
            if (items.length > 1) _dots(items.length),
          ],
        );
      },
    );
  }

  Widget _heroCard(MediaItem item, bool active, double width) {
    final tags = _heroTags(item);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: width * 0.012, vertical: 8),
      child: AnimatedScale(
        scale: active ? 1 : 0.88,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOut,
        child: AnimatedOpacity(
          opacity: active ? 1 : 0.55,
          duration: const Duration(milliseconds: 260),
          child: GestureDetector(
            key: ValueKey('moyi-hero-${item.id}'),
            behavior: HitTestBehavior.opaque,
            onTap: () => _open(item),
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                border: Border.all(
                  color: MoyiStyle.purple.withValues(alpha: 0.45),
                  width: 1.2,
                ),
                boxShadow: [
                  BoxShadow(
                    color: MoyiStyle.purple.withValues(alpha: 0.25),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(24),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    // 竖封面进横框：模糊底铺满 + 原图居中完整显示，
                    // 不裁切不拉伸；预览视频同口径 contain 完整画面。
                    Positioned.fill(
                      child: ImageFiltered(
                        imageFilter: ui.ImageFilter.blur(
                          sigmaX: 18,
                          sigmaY: 18,
                        ),
                        child: StoryCover(
                          item: item,
                          cacheWidth:
                              (width *
                                      (widget.large ? 0.86 : 0.68) *
                                      MediaQuery.devicePixelRatioOf(context))
                                  .ceil(),
                        ),
                      ),
                    ),
                    Positioned.fill(
                      child: StoryCover(
                        item: item,
                        fit: BoxFit.contain,
                        cacheWidth:
                            (width *
                                    (widget.large ? 0.86 : 0.68) *
                                    MediaQuery.devicePixelRatioOf(context))
                                .ceil(),
                      ),
                    ),
                    if (active &&
                        _phase == HeroPreviewPhase.playing &&
                        _player?.textureId != null)
                      Positioned.fill(
                        child: AnimatedOpacity(
                          opacity: 1,
                          duration: const Duration(milliseconds: 350),
                          child: FittedBox(
                            fit: BoxFit.contain,
                            child: SizedBox(
                              width: 320,
                              height: 320 / _player!.displayAspectRatio,
                              child: Texture(textureId: _player!.textureId!),
                            ),
                          ),
                        ),
                      ),
                    Positioned.fill(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            stops: const [0.55, 0.85, 1],
                            colors: [
                              Colors.transparent,
                              const Color(0xFF0B0617).withValues(alpha: 0.35),
                              const Color(0xFF0B0617).withValues(alpha: 0.78),
                            ],
                          ),
                        ),
                      ),
                    ),
                    // 标题 + 类型小字压画面下沿，无面板无按钮，
                    // 整卡点击进详情页内播（2026-12-09 用户令）。
                    Positioned(
                      left: 14,
                      right: 14,
                      bottom: 10,
                      child: IgnorePointer(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              item.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 15,
                                height: 1.1,
                                fontWeight: FontWeight.w800,
                                color: Colors.white,
                                shadows: [
                                  Shadow(color: Colors.black87, blurRadius: 6),
                                ],
                              ),
                            ),
                            if (tags.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Row(
                                children: [
                                  for (var i = 0; i < tags.length; i++) ...[
                                    if (i > 0) const SizedBox(width: 7),
                                    _tagDot(
                                      tags[i],
                                      MoyiStyle.tagDotColors[i %
                                          MoyiStyle.tagDotColors.length],
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// hero 卡底部的分类标签：真实分类优先，其次推荐理由，再次 badge，
  /// 都没有时用种类名；最多 3 个，不编造。
  static List<String> _heroTags(MediaItem item) {
    final tags = <String>[
      ...item.categories,
      for (final tag in item.recTags) tag.text,
      if (item.badge.isNotEmpty) item.badge,
      homeKindLabel(item.kind),
    ].where((tag) => tag.trim().isNotEmpty).toList();
    return tags.take(3).toList();
  }

  Widget _tagDot(String label, Color color) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 5,
          height: 5,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: color,
            boxShadow: [
              BoxShadow(color: color.withValues(alpha: 0.8), blurRadius: 6),
            ],
          ),
        ),
        const SizedBox(width: 3),
        Text(
          label,
          style: const TextStyle(fontSize: 9.5, color: Color(0xFFD3C6EA)),
        ),
      ],
    );
  }

  Widget _dots(int count) {
    return Padding(
      key: const Key('moyi-hero-dots'),
      padding: const EdgeInsets.only(top: 6, bottom: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var i = 0; i < count; i++)
            AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              margin: const EdgeInsets.symmetric(horizontal: 2.5),
              width: i == _page ? 16 : 5,
              height: 4,
              decoration: BoxDecoration(
                gradient: i == _page ? MoyiStyle.hotGradient : null,
                color: i == _page ? null : Colors.white.withValues(alpha: 0.22),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
        ],
      ),
    );
  }
}
