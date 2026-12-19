import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../models/chapter_media.dart';
import '../../services/comic_page_layout.dart';
import 'comic_curl_pager.dart';
import 'comic_image_tile.dart';

/// 漫画页面视图：条漫（连续滚动）与翻页（卷页）两种模式。
///
/// 翻页模式用 [ComicCurlPager]：与小说同一套卷页交互、同一个
/// ReaderPageCurl；墨水屏下动画全是残影，退回普通 PageView。
/// 只负责版式与手势，进度记录、布局缓存和图片尺寸回调都由调用方持有，
/// 行为与拆分前保持一致（同一组 ValueKey 与滚动控制器）。
class ComicReaderViewport extends StatelessWidget {
  const ComicReaderViewport({
    super.key,
    required this.images,
    required this.generation,
    required this.pagedMode,
    required this.pageController,
    required this.ensurePageController,
    required this.scrollController,
    required this.layoutFor,
    required this.onPageChanged,
    required this.onImageReady,
    required this.onImageFailed,
    required this.onOpenImage,
    this.providerFactory,
    this.einkMode = false,
    this.chapterTail,
  });

  final List<ComicImage> images;
  final int generation;
  final bool pagedMode;
  final PageController? pageController;

  /// 翻页模式第一次构建时创建 [PageController]（章节切换后会重置）。
  final PageController Function() ensurePageController;
  final ScrollController scrollController;
  final ComicPageLayout Function(double width) layoutFor;
  final ValueChanged<int> onPageChanged;
  final void Function(int index, int width, int height) onImageReady;
  final ValueChanged<int> onImageFailed;
  final ValueChanged<int> onOpenImage;
  final ImageProvider<Object> Function(ComicImage image)? providerFactory;

  /// 墨水屏：翻页不动卷页动画，退回普通 PageView（与小说的 eink 零动画一致）。
  final bool einkMode;

  /// 条漫章尾（本章完/下一章入口）：拼在最后一页之后随滚动露出；
  /// 翻页模式不挂，章尾不占页码。为空时列表只有图片页。
  final Widget? chapterTail;

  static const double chapterTailExtent = 168;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = math.min(math.max(constraints.maxWidth, 1.0), 900.0);
      final layout = layoutFor(width);
      if (pagedMode) {
        return _pagedView(width, pageController ?? ensurePageController());
      }
      return _stripView(width, layout);
    },
  );

  Widget _pagedView(double width, PageController controller) {
    if (einkMode) {
      return PageView.builder(
        key: const ValueKey('comic-reader-paged-view'),
        controller: controller,
        itemCount: images.length,
        onPageChanged: onPageChanged,
        itemBuilder: (context, index) => _tile(width, index),
      );
    }
    return ComicCurlPager(
      controller: controller,
      itemCount: images.length,
      itemBuilder: (index) => _tile(width, index),
      onPageChanged: onPageChanged,
    );
  }

  Widget _stripView(double width, ComicPageLayout layout) => ListView.builder(
    key: const ValueKey('comic-reader-pages'),
    controller: scrollController,
    padding: EdgeInsets.zero,
    addAutomaticKeepAlives: false,
    // 邻页已由 precache 暖进内存缓存；滚动缓存区再放大一屏，
    // 下滑时图块提前建好，不等滚到才开始加载。
    scrollCacheExtent: const ScrollCacheExtent.pixels(1200),
    itemCount: images.length + (chapterTail == null ? 0 : 1),
    itemExtentBuilder: (index, _) =>
        index < layout.pageCount ? layout.heightAt(index) : chapterTailExtent,
    itemBuilder: (context, index) => index < images.length
        ? _tile(width, index)
        : Center(
            child: SizedBox(width: width, child: chapterTail),
          ),
  );

  Widget _tile(double width, int index) => Center(
    child: SizedBox(
      width: width,
      child: ComicImageTile(
        key: ValueKey('comic-image-$generation-$index'),
        image: images[index],
        pageNumber: index + 1,
        providerFactory: providerFactory,
        onReady: (w, h) => onImageReady(index, w, h),
        onFailure: () => onImageFailed(index),
        onTap: () => onOpenImage(index),
      ),
    ),
  );
}
