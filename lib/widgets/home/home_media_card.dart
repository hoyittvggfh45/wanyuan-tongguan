import 'dart:async';
import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../../actress/actress_avatar.dart' show ActressAvatarImage;
import '../../models/media_item.dart';
import '../../services/app_theme.dart';
import '../../services/content_filter.dart';
import '../../services/local_media_proxy.dart';
import '../../services/poster_cache.dart';
import '../../services/shell_proxy_url.dart';
import '../cover_preview.dart';
import '../cover_tag_chip.dart';
import '../media_card.dart' show mediaLengthLabel;
import 'home_design.dart';
import '../series_detail/moyi_detail_theme.dart';

String homeKindLabel(String kind) => switch (kind) {
  'video' => '短剧',
  'film' => '点播',
  'manju' => '漫剧',
  'manga' => '漫画',
  'audio' => '听书',
  _ => '小说',
};

IconData homeKindIcon(String kind) => switch (kind) {
  'video' => LucideIcons.clapperboard,
  'film' => LucideIcons.clapperboard,
  'manju' => LucideIcons.film,
  'manga' => LucideIcons.image,
  'audio' => LucideIcons.headphones,
  _ => LucideIcons.book_open,
};

/// 评分文案：整数不带小数位（`9.3分` / `9分`）。
String homeScoreText(double score) => score == score.roundToDouble()
    ? '${score.toStringAsFixed(0)}分'
    : '${score.toStringAsFixed(1)}分';

/// 封面图：加载失败按退避重试，总共最多 3 次尝试（首次 + 2 次重试）。
///
/// 背景：慢网下单张封面要十几秒，一排卡片并行拉取很容易超时/断连；
/// 以前失败一次就定格占位图。失败由 [CachedNetworkImage.errorListener]
/// 触发（不在 build 里起副作用），每次重试换 key 强制图片组件重新拉取——
/// 失败不进磁盘缓存，flutter_cache_manager 失败后也会把该条从内存中的
/// 在途表里摘掉（WebHelper 失败分支 finally 里 `_memCache.remove(key)`），
/// 所以重建真的会重新发请求，不会重放旧错误。
/// 封面地址为空不重试；dispose 时取消待重试的 Timer。
class StoryCover extends StatefulWidget {
  final MediaItem item;
  final int cacheWidth;
  final Alignment alignment;

  /// How the poster fills its box.
  ///
  /// `cover` is the default: the grid cell itself is a tall 5:7 card, so
  /// cropping a little is fine. A desktop feed card is a landscape window
  /// instead — the same 9:16 poster laid out by width overflows several
  /// times, leaving only the top slice visible. Pass [BoxFit.contain] there
  /// so the whole poster fits (letterboxed black, matching the desktop
  /// video's `VideoFit.contain`).
  final BoxFit fit;

  /// 每次失败后等多久再试，默认 2 秒、6 秒。只供测试缩短等待，产品代码不传。
  final List<Duration> retryDelays;

  /// 封面加载失败通知（素人头像轮换用：这张打不开就立刻换
  /// 下一张，不等重试退避定格占位）。不传不通知、行为不变。
  final VoidCallback? onLoadError;

  /// 总尝试次数：首次 + 重试次数。
  static const int maxAttempts = 3;

  const StoryCover({
    super.key,
    required this.item,
    required this.cacheWidth,
    this.alignment = Alignment.center,
    this.fit = BoxFit.cover,
    this.retryDelays = const [Duration(seconds: 2), Duration(seconds: 6)],
    this.onLoadError,
  });

  @override
  State<StoryCover> createState() => _StoryCoverState();
}

class _StoryCoverState extends State<StoryCover> {
  int _attempt = 0;
  Timer? _retryTimer;

  @override
  void didUpdateWidget(StoryCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.cover != widget.item.cover) {
      _cancelRetry();
      _attempt = 0;
    }
  }

  @override
  void dispose() {
    _cancelRetry();
    super.dispose();
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  void _onLoadError(Object _) {
    if (!mounted) return;
    if (widget.item.cover.isEmpty) return;
    widget.onLoadError?.call();
    if (_attempt >= StoryCover.maxAttempts - 1) return;
    if (_retryTimer != null) return; // 同一次失败只排一个重试
    final delays = widget.retryDelays;
    final delay = delays.isEmpty
        ? Duration.zero
        : delays[_attempt.clamp(0, delays.length - 1)];
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      if (!mounted) return;
      setState(() => _attempt++);
    });
  }

  @override
  Widget build(BuildContext context) {
    // 封面为空/加载失败：照演员库头像口径出名字首字占位，不留空白块
    // （女优 folder 卡站方无照片时靠这个认人）。标题为空才退图标。
    // 占位懒建：图已加载的卡每帧重建不再白建 CustomPaint+首字，
    // 只有 placeholder/error 真触发时才建（列表滑动每卡都走 build）。
    Widget fallback() {
      final title = widget.item.title.trim();
      return CustomPaint(
        painter: _CoverArtwork(widget.item.kind),
        child: Center(
          child: title.isEmpty
              ? Icon(
                  homeKindIcon(widget.item.kind),
                  color: moyiInkNow.withValues(alpha: 0.32),
                  size: 38,
                )
              : Text(
                  title.characters.first,
                  style: TextStyle(
                    color: moyiInkNow.withValues(alpha: 0.55),
                    fontSize: 44,
                    fontWeight: FontWeight.w700,
                  ),
                ),
        ),
      );
    }

    // 女优 folder 卡封面为空：按名走头像候选链（上次成功→JavDB
    // 同名→潮流同名，成功账/黑名单与演员库共用），全失败才首字
    // 占位。补图只进缓存账，不写导入库（只读口径）。
    final avatarName = widget.item.actressAvatarName.trim();
    Widget avatarFallback() => avatarName.isEmpty
        ? fallback()
        : ActressAvatarImage(
            name: avatarName,
            candidates: const [],
            placeholder: fallback(),
            fit: widget.fit,
          );
    if (widget.item.cover.isEmpty) return avatarFallback();
    // 蜘蛛给的封面形态不止一种：旧壳代理地址（127.0.0.1/proxy?p=）、
    // proxy://do=py 形态（danai 加密图）、http 明文图（系统禁明文直取）、
    // 回环 proxy 不透明形态（蜘蛛写死 9978 端口）。只解 p= 包的
    // 老路会让后三种在手机上永远失败（深紫占位图），统一走
    // resolveCoverUrl 换成图片组件能直接取的地址；本地代理没起
    // 来时退化为老行为。
    final resolved = resolveCoverUrl(
      widget.item.cover,
      proxyBase: LocalMediaProxy.instance.baseUrl,
      extraHeaders: widget.item.coverHeaders,
    );
    // data:image 封面（py 解密后脚本回 data URI）：网络图组件认
    // 不了，解字节走内存图，失败回占位/头像链。
    final dataBytes = decodeDataImageUri(resolved.url);
    if (dataBytes != null) {
      return Image.memory(
        dataBytes,
        fit: widget.fit,
        alignment: widget.alignment,
        cacheWidth: widget.cacheWidth.clamp(1, 1200),
        frameBuilder: (context, child, frame, _) =>
            frame == null ? fallback() : child,
        errorBuilder: (context, error, stack) => avatarFallback(),
      );
    }
    // 重试改裸图直取（2026-12-19 全站没封面兜底）：缓存管理器
    // （sqflite/文件服务）一坏，旧重试同路重拉必再失败定格占位；
    // 第二次起绕开 PosterCache 用 Image.network 直取，缓存坏
    // 不连累封面。失败仍按退避排下一次。
    if (_attempt > 0) {
      return Image.network(
        resolved.url,
        key: ValueKey('story-cover-plain-$_attempt'),
        headers: resolved.headers,
        fit: widget.fit,
        alignment: widget.alignment,
        cacheWidth: widget.cacheWidth.clamp(1, 1200),
        frameBuilder: (context, child, frame, _) =>
            frame == null ? fallback() : child,
        errorBuilder: (context, error, stack) {
          _onLoadError(error);
          return avatarFallback();
        },
      );
    }
    return CachedNetworkImage(
      // 换 key 强制重建：同一地址失败后不换 key，图片组件不会重新发请求。
      key: ValueKey('story-cover-attempt-$_attempt'),
      cacheManager: PosterCache.instance,
      imageUrl: resolved.url,
      httpHeaders: resolved.headers,
      fit: widget.fit,
      alignment: widget.alignment,
      memCacheWidth: widget.cacheWidth.clamp(1, 1200),
      // 不淡入：滑动时新封面成排加载，每张 220ms 透明度动画 =
      // 成排卡每帧重绘，滑动发涩；封面直接出图。
      fadeInDuration: Duration.zero,
      fadeOutDuration: Duration.zero,
      placeholder: (_, _) => fallback(),
      // 站方封面死了也按名补头像（女优卡），普通卡仍首字占位。
      errorWidget: (_, _, _) => avatarFallback(),
      errorListener: _onLoadError,
    );
  }
}

/// An original geometric cover is useful even when an upstream image fails.
class _CoverArtwork extends CustomPainter {
  final String kind;

  /// 构造时定格的占位色（主题色在 build 时取）：shouldRepaint
  /// 只比 kind+色，旧实现恒 true，占位卡滚动中每帧重画渐变+圆环。
  final List<Color> colors;

  final Color ink = moyiInkNow;

  _CoverArtwork(this.kind) : colors = _colorsFor(kind);

  static List<Color> _colorsFor(String kind) {
    final pal = activeBackgroundPalette();
    return pal != null
        ? [pal.surfaceHigh, pal.gradientBottom]
        : switch (kind) {
            // 影视/短剧占位走魔蚁深紫蓝渐变（与全页底同套），不再用棕色。
            'video' ||
            'film' => [moyiPageGradient.colors[0], moyiPageGradient.colors[2]],
            'manju' => [const Color(0xFF8B557E), const Color(0xFF35283D)],
            'manga' => [const Color(0xFF6F6887), const Color(0xFF343349)],
            'audio' => [const Color(0xFF426C78), const Color(0xFF233B42)],
            _ => [const Color(0xFF6A7964), const Color(0xFF293C35)],
          };
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors,
        ).createShader(Offset.zero & size),
    );
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8
      ..color = ink.withValues(alpha: 0.22);
    final center = Offset(size.width * 0.92, size.height * 0.30);
    for (var i = 0; i < 6; i++) {
      canvas.drawCircle(center, size.width * (0.27 + i * 0.14), line);
    }
    canvas.save();
    canvas.translate(size.width * 0.17, size.height * 0.74);
    canvas.rotate(-math.pi / 5);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(0, 0, size.width * 1.1, size.height * 0.13),
        const Radius.circular(4),
      ),
      Paint()..color = moyiPurple.withValues(alpha: 0.25),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CoverArtwork oldDelegate) =>
      oldDelegate.kind != kind ||
      oldDelegate.colors[0] != colors[0] ||
      oldDelegate.colors[1] != colors[1] ||
      oldDelegate.ink != ink;
}

/// The one book card on the shelf.
///
/// 旧版是「白卡 + 阴影 + 评分角标 + 两行简介 + 彩色 chip 行」的模板卡，信息
/// 密度高但每一层都在抢注意力。新版把封面直接铺在画布上、只留三行字：
/// 书名、作者/评分/一句推荐理由。封面自己就是卡片，阴影和描边都不要——
/// 画布是 #F6F6F6，封面的色块已经足够把它和背景分开。
///
/// 简介不进网格：网格负责扫，主视觉负责读。
class HomeMediaCard extends StatelessWidget {
  final MediaItem item;
  final VoidCallback onTap;

  /// Laid-out cell width. The feed already knows it (it sized the grid
  /// delegate with it), and passing it in avoids a [LayoutBuilder] per card.
  final double? coverWidth;

  /// 副标题里带作品长度（「200万字」「共103集」）。首页的推荐卡不需要它，
  /// 搜索结果需要——长度是判断一本书能不能读下去的关键信息。
  final bool showLength;

  /// 封面自动预览片头（2026-12-09 用户令所有视频列表封面
  /// 自动播放预览）：传了且是视频 kind 时，可见卡卡内静音
  /// 预览（全局并发协调，失败留封面）。[previewId] 全局唯一。
  final CoverPreviewResolver? previewResolver;
  final String previewId;

  const HomeMediaCard({
    super.key,
    required this.item,
    required this.onTap,
    this.coverWidth,
    this.showLength = false,
    this.previewResolver,
    this.previewId = '',
  });

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    final scaler = MediaQuery.textScalerOf(context);
    final meta = _metaText(item, showLength: showLength);
    final card = _CardWidth(
      width: coverWidth,
      builder: (width) => HomePressable(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        semanticLabel: item.title,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 5 / 7,
              child: RepaintBoundary(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      StoryCover(
                        item: item,
                        cacheWidth: (width * pixelRatio).ceil(),
                      ),
                      if (previewResolver != null && isVideoKind(item.kind))
                        CoverPreviewLayer(
                          previewId:
                              previewId.isEmpty ? item.id : previewId,
                          resolve: previewResolver!,
                        ),
                      // 只有带配色的角标才是促销标签；没有颜色的 tag 是
                      // 搜索结果里的分类文字，不在封面上重复。
                      if (item.tag case final MediaTag tag when tag.hasColors)
                        Positioned(
                          left: 8,
                          top: 8,
                          right: 8,
                          child: Align(
                            alignment: Alignment.topLeft,
                            child: CoverTagChip(
                              key: const Key('home_card_tag'),
                              label: tag.text,
                              colors: tag.colorsFor(dark: palette.dark),
                            ),
                          ),
                        ),
                      if (item.ep.isNotEmpty && isVideoKind(item.kind))
                        Positioned(
                          left: 8,
                          right: 8,
                          bottom: 8,
                          child: Align(
                            alignment: Alignment.bottomRight,
                            child: Text(
                              item.ep,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                height: 1.2,
                                fontWeight: FontWeight.w600,
                                shadows: [
                                  Shadow(
                                    color: Color(0xCC000000),
                                    blurRadius: 2,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              height: scaler.scale(15) * 1.35 * 2,
              child: Text(
                item.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  height: 1.35,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
            if (meta.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                meta,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  height: 1.3,
                  color: moyiMutedOnDark,
                ),
              ),
            ],
          ],
        ),
      ),
    );
    // 内容过滤弱化模式：命中半透明灰度保留占位（隐藏由列表级
    // 过滤处理，卡片不留空洞）。配置变化靠列表重绘带入。
    final prefs = ContentFilterPreferences.instance;
    final verdict = ContentFilter.verdictForItem(
      prefs.config.value,
      item,
      watchedIds: prefs.watchedIds,
    );
    if (verdict != ContentFilterVerdict.weaken) return card;
    return Opacity(
      opacity: 0.45,
      child: ColorFiltered(
        colorFilter: const ColorFilter.matrix(<double>[
          0.2126, 0.7152, 0.0722, 0, 0,
          0.2126, 0.7152, 0.0722, 0, 0,
          0.2126, 0.7152, 0.0722, 0, 0,
          0, 0, 0, 1, 0,
        ]),
        child: card,
      ),
    );
  }

  /// 作者 · 第一条推荐理由 · 评分。都是 11sp 的一行灰字，不抢书名。
  static String _metaText(MediaItem item, {bool showLength = false}) {
    final score = item.score;
    final length = showLength ? mediaLengthLabel(item) : '';
    return [
      if (item.author.isNotEmpty) item.author,
      if (item.recTags.isNotEmpty) item.recTags.first.text,
      if (length.isNotEmpty) length,
      if (score != null) homeScoreText(score),
      if (item.author.isEmpty &&
          item.recTags.isEmpty &&
          score == null &&
          item.kind != 'book')
        item.categoryLabel.isNotEmpty
            ? item.categoryLabel
            : homeKindLabel(item.kind),
    ].join(' · ');
  }
}

/// Hands the child its available width, either measured here or supplied by a
/// caller that already knows it.
class _CardWidth extends StatelessWidget {
  final double? width;
  final Widget Function(double width) builder;

  const _CardWidth({required this.width, required this.builder});

  @override
  Widget build(BuildContext context) {
    final known = width;
    if (known != null) return builder(known);
    return LayoutBuilder(
      builder: (context, constraints) => builder(constraints.maxWidth),
    );
  }
}
