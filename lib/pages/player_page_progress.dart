part of 'player_page.dart';

/// 播放页的进度保存：续播历史条目的构造。
///
/// 与原实现逐字一致，只是从 `player_page.dart` 挪进 part 文件，避免主文件
/// 继续超过行数预算；同库扩展仍是 `_PlayerPageState` 的方法。
extension _PlayerPageProgress on _PlayerPageState {
  Map<String, dynamic> _historyEntry(
    int index,
    NativePlayer player, {
    bool completed = false,
  }) {
    final durationMs = player.duration > Duration.zero
        ? player.duration.inMilliseconds
        : 0;
    final rawPositionMs = player.position.inMilliseconds;
    final positionMs = durationMs > 0
        ? rawPositionMs.clamp(0, durationMs)
        : rawPositionMs < 0
        ? 0
        : rawPositionMs;
    final unitProgress = completed
        ? 1.0
        : durationMs > 0
        ? positionMs / durationMs
        : 0.0;
    return {
      'id': widget.bookId,
      'kind': _historyKind,
      'title': widget.title,
      'bookId': widget.bookId,
      'seriesId': widget.bookId,
      'episodeId': widget.eps[index].itemId,
      'chapterId': widget.eps[index].itemId,
      'episode': index,
      if (widget.eps.isNotEmpty) 'chapterCount': widget.eps.length,
      'progress': unitProgress,
      if (completed) 'completed': true,
      'position': positionMs / 1000,
      'duration': durationMs / 1000,
      'maxScroll': durationMs / 1000,
      'cover': widget.cover,
      // 来源站随历史落盘：历史自动入书架靠它认站回播放链，
      // 此前不写，影视/网盘历史入架后认不出来源只能按标题
      // 搜同名，续播位置也接不上（12.92 记忆核查定根）。
      'source': widget.sourceScopeId == null
          ? 'fanqie'
          : 'engine:${widget.sourceScopeId}',
      // 播放线路随历史保存（本地/网盘/在线各存各的）：集 id
      // 里的 flag 是线路名，来源类别按来源站判；收藏/历史
      // 打开按原线路续播，不串到别的线路。
      ...PlayRouteRecord.of(
        routeId: playRouteIdOfEpisodeItemId(widget.eps[index].itemId),
        label: playRouteIdOfEpisodeItemId(widget.eps[index].itemId),
        source: widget.sourceScopeId ?? '',
        // 实际链接随历史保存（原始地址）：书架打开直接播
        // 保存链接，不重新搜索/取流被盾拦。
        url: _currentSource?.url ?? '',
        originalUrl: _currentSource?.originalUrl ?? '',
        headers: _currentSource?.headers ?? const {},
        episodeId: widget.eps[index].itemId,
      ).toFields(),
      'episodeTitle': widget.eps[index].title,
      'time': DateTime.now().millisecondsSinceEpoch,
    };
  }
}
