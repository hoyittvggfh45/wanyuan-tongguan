import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../services/site_thumb_cache.dart';

/// 站点透视缩图（魔蚁同步批 C1）：卡片里 16:9 的封面区。
///
/// 宫格已改懒加载 sliver（2026-12-18 滑动卡顿定根），卡只在进
/// cacheExtent 时才建；旧逐卡滚动监听+可见性 gate 每帧 O(站数)
/// 树遍历已撤，改停留门槛：建卡后停稳 300ms 才取数，快滑扫过
/// 的卡 dispose 时取消定时器不触发整站目录请求。
///
/// 任一环失败（取数回 null、图片加载失败）回落 [fallback]（站标 /
/// 首字块），卡片形状不变、不塌、不挂假图；失败不记缓存，下次打开
/// 弹窗重试，本次弹窗内靠 _done 不再重拉。
class SiteThumbImage extends StatefulWidget {
  const SiteThumbImage({
    super.key,
    required this.siteId,
    required this.fallback,
    this.cache,
    this.fetcher,
    this.imageBuilder,
  });

  final String siteId;

  /// 无图时的回落形态（站名首字块等），由调用方按自家卡片样式给。
  final Widget fallback;

  /// 封面地址缓存；与 [fetcher] 都传才拉缩图，缺一即只显示回落。
  final SiteThumbCache? cache;
  final SiteThumbFetcher? fetcher;

  /// 图片渲染缝（测试 / 预览注入假图用）；为空走 CachedNetworkImage。
  final Widget Function(String url)? imageBuilder;

  @override
  State<SiteThumbImage> createState() => _SiteThumbImageState();
}

class _SiteThumbImageState extends State<SiteThumbImage> {
  String? _url;
  bool _started = false;
  bool _done = false;
  Timer? _dwellTimer;

  @override
  void initState() {
    super.initState();
    _url = widget.cache?.cachedUrl(widget.siteId);
    if (_url != null) {
      _done = true;
      return;
    }
    _scheduleFetch();
  }

  void _scheduleFetch() {
    _dwellTimer?.cancel();
    _dwellTimer = Timer(const Duration(milliseconds: 300), _maybeFetch);
  }

  @override
  void didUpdateWidget(SiteThumbImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.siteId != widget.siteId ||
        !identical(oldWidget.cache, widget.cache) ||
        !identical(oldWidget.fetcher, widget.fetcher)) {
      _dwellTimer?.cancel();
      _url = widget.cache?.cachedUrl(widget.siteId);
      _started = false;
      _done = _url != null;
      if (_url == null) _scheduleFetch();
    }
  }

  @override
  void dispose() {
    _dwellTimer?.cancel();
    super.dispose();
  }

  void _maybeFetch() {
    if (!mounted || _started || _done) return;
    final cache = widget.cache;
    final fetcher = widget.fetcher;
    if (cache == null || fetcher == null) {
      _done = true;
      return;
    }
    final cached = cache.cachedUrl(widget.siteId);
    if (cached != null) {
      setState(() {
        _url = cached;
        _done = true;
      });
      return;
    }
    _started = true;
    unawaited(_load(cache, fetcher));
  }

  Future<void> _load(SiteThumbCache cache, SiteThumbFetcher fetcher) async {
    final url = await cache.thumbUrlFor(widget.siteId, fetcher);
    if (!mounted) return;
    setState(() {
      _url = url;
      _done = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final url = _url;
    if (url == null || url.isEmpty) return widget.fallback;
    final builder = widget.imageBuilder;
    if (builder != null) return builder(url);
    return CachedNetworkImage(
      imageUrl: url,
      fit: BoxFit.cover,
      // 卡片缩图按卡宽量级解码，不全尺寸进内存。
      memCacheWidth: 360,
      placeholder: (context, _) => widget.fallback,
      errorWidget: (context, _, _) => widget.fallback,
    );
  }
}
