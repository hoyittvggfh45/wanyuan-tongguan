/// 书架增量翻页（窗口式分页）纯逻辑。
///
/// 上游 1.0.207 书架是本地集合、没有网络分页：strings 里书架库
/// （library_page 同库）无 loadMore/hasMore，只有可见条目缓存
/// （_VisibleEntriesCache/_invalidateVisibleEntries）、封面预取
/// （precacheShelfCover）与性能作用域（shelf_performance_scope）。
/// 分页状态机在上游的搜索/首页/短剧 feed 里：近底触发
/// （_maybeLoadMore）、内容不满一屏时排程续载
/// （_scheduleLoadMoreIfNeeded/_continueEmptyLoadMore）、页脚三态
/// （loading/failed/exhausted）与手动重试（retryLoadMore）。
///
/// 本地书架可达上千条（番茄书架导入 1000 本），全量 itemCount 让
/// 滚动缓存区与封面解码随总量涨。这里按同一行为自研：先露一页，
/// 滚近窗口尾部或内容不满屏时逐页放行，页脚给手动「加载更多」
/// 兜底（自动触发被手势/版式挡住时也能继续），放完明示全部。
/// 数据重载不重置窗口（锚点不丢），切 tab/筛选才回第一页。
class ShelfPager {
  ShelfPager({
    this.pageSize = 60,
    this.prefetchThresholdItems = 12,
    this.bottomThresholdPx = 600,
  }) : _shown = pageSize;

  /// 每页放行条数：宫格 3 列即 20 行，足够填满两屏又不全量建卡。
  final int pageSize;

  /// 建到距窗口尾部这么多条以内就预取下一页（不等滚到底）。
  final int prefetchThresholdItems;

  /// 滚动位置距底部这么多像素以内就预取下一页。
  final double bottomThresholdPx;

  int _shown;
  int _total = 0;

  int get total => _total;

  /// 当前应渲染条数（不超过总量）。
  int get visibleCount => _shown < _total ? _shown : _total;

  bool get hasMore => visibleCount < _total;

  /// 切 tab / 筛选：回第一页。
  void reset() => _shown = pageSize;

  /// 数据重载后同步总量：窗口只钳制不重置，正在看的位置不被
  /// 后台刷新（进度/更新检测）打回第一页；总量缩到一页内时
  /// 窗口至少保留一页，之后再涨回来不用从头滚。
  void syncTotal(int total) {
    _total = total < 0 ? 0 : total;
    if (_shown < pageSize) _shown = pageSize;
  }

  /// 放行下一页；已放完返回 false（调用方据此不重建）。
  bool grow() {
    if (!hasMore) return false;
    _shown += pageSize;
    return true;
  }

  /// itemBuilder 建到 [index] 时是否该预取：窗口尾部
  /// [prefetchThresholdItems] 条内、且还有下一页。
  /// 内容不满一屏时尾部条目首帧就被建到，靠它逐页续载填满，
  /// 不会停在半屏等用户滚一个滚不动的列表。
  bool shouldGrowForIndex(int index) =>
      hasMore && index >= visibleCount - prefetchThresholdItems;

  /// 滚动近底是否该预取。[maxScrollExtent] 为 0（内容不满屏）
  /// 时同样成立，续载到能滚或放完为止。
  bool shouldGrowForScroll(double pixels, double maxScrollExtent) =>
      hasMore && pixels >= maxScrollExtent - bottomThresholdPx;
}

/// 按键去重、保序留首条：书架旧记录可能同键双卡（kind 记错的
/// 异名记录），同键进 Grid/List 会撞 ValueKey 直接抛错；排序后
/// 首条是最近读/最近加入的那条，留它。
List<T> dedupeShelfEntries<T>(List<T> entries, String Function(T) keyOf) {
  final seen = <String>{};
  return [
    for (final entry in entries)
      if (seen.add(keyOf(entry))) entry,
  ];
}
