import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../../models/book_comment.dart';
import '../../models/chapter_ideas.dart';
import '../../models/comment_identity.dart';
import '../../models/comment_reply.dart';
import '../../services/reader_preferences.dart';
import '../author_liked_badge.dart';
import '../comment_byline.dart';
import '../comment_emoji.dart';
import '../comment_images.dart';
import '../home/home_design.dart';
import 'reader_theme.dart';

/// Comments for the paragraph whose bubble was tapped.
///
/// Note: the supplied official screenshot defines the sheet layout — see
/// .agents/notes/implemented/feature/2026-09-11-reader-paragraph-bubble.md
class ReaderIdeasSheet extends StatefulWidget {
  final ChapterIdeas ideas;

  /// Loads one page of the paragraph's comments. [cursor] is the previous
  /// page's offset, null on the first request.
  final Future<BookCommentPage> Function(
    ParagraphIdeas paragraph,
    String? cursor,
  )
  loadComments;
  final ReaderThemePreset preset;
  final int? initialParaIndex;

  /// Loads a comment's replies on first expand; null disables the affordance.
  ///
  /// Replies are read-only here for the same reason as the detail page: the
  /// backend exposes counts but no reaction writes (issue #95).
  final Future<CommentReplyPage> Function(BookComment comment)? replyLoader;
  final String authorId;
  final Future<String> Function()? loadAuthorId;

  /// 为 true 时不构造头像与评论图片组件，避免发起网络请求与墨水屏刷屏负载
  /// （上游 46d35cc）。
  final bool hideImages;
  final ValueChanged<bool>? onHideImagesChanged;

  const ReaderIdeasSheet({
    super.key,
    required this.ideas,
    required this.loadComments,
    required this.preset,
    this.initialParaIndex,
    this.replyLoader,
    this.authorId = '',
    this.loadAuthorId,
    this.hideImages = false,
    this.onHideImagesChanged,
  });

  @override
  State<ReaderIdeasSheet> createState() => _ReaderIdeasSheetState();
}

class _ReaderIdeasSheetState extends State<ReaderIdeasSheet> {
  ParagraphIdeas? _paragraph;
  BookCommentPage? _page;

  /// Lifecycle of the next page: nothing in flight ([_MoreStatus.idle]), the
  /// request is out ([_MoreStatus.fetching]), the result is waiting for the
  /// fling to end ([_MoreStatus.held]), or the last request failed
  /// ([_MoreStatus.failed]).
  _MoreStatus _moreStatus = _MoreStatus.idle;
  BookCommentPage? _heldPage;

  bool _loading = false;
  bool _failed = false;
  late String _authorId = commentAccountId(widget.authorId);
  late bool _hideImages = widget.hideImages;
  final ScrollController _scroll = ScrollController();

  Color get _textColor =>
      widget.preset.isDark ? widget.preset.textColor : const Color(0xFF111111);

  Color get _mutedColor => const Color(0xFF999999);

  bool get _nearEnd => _scroll.hasClients && _scroll.position.extentAfter < 400;

  @override
  void initState() {
    super.initState();
    final paragraphs = widget.ideas.withIdeas;
    if (paragraphs.isEmpty) return;
    _paragraph = paragraphs.firstWhere(
      (paragraph) => paragraph.paraIndex == widget.initialParaIndex,
      orElse: () => paragraphs.first,
    );
    unawaited(_load());
    final loader = widget.loadAuthorId;
    if (_authorId.isEmpty && loader != null) unawaited(_loadAuthor(loader));
  }

  // Book details can prefix the author account ID with its novel namespace;
  // commentAccountId strips it (and sentinels) so byline matching is exact.
  Future<void> _loadAuthor(Future<String> Function() loader) async {
    try {
      final id = commentAccountId(await loader());
      if (mounted && id.isNotEmpty) setState(() => _authorId = id);
    } catch (_) {
      // Comments can still be read without a verified author badge.
    }
  }

  @override
  void didUpdateWidget(ReaderIdeasSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.hideImages != widget.hideImages) {
      _hideImages = widget.hideImages;
    }
  }

  void _toggleHideImages() {
    final next = !_hideImages;
    setState(() => _hideImages = next);
    widget.onHideImagesChanged?.call(next);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// Pagination runs on scroll notifications only. The request goes out as soon
  /// as the footer comes into view, hiding the network latency under the
  /// ongoing motion; the append itself waits for the motion to stop — laying
  /// out twenty fresh rows mid-fling shows up as a dropped frame (measured
  /// 28-41ms in the frame-cost test).
  bool _onScrollNotification(ScrollNotification notification) {
    if (notification is ScrollEndNotification) {
      unawaited(_settleAfterScroll());
    } else if (_moreStatus == _MoreStatus.idle &&
        _page != null &&
        _page!.hasMore &&
        notification.metrics.extentAfter < 400) {
      unawaited(_fetchNextPage());
    }
    return false;
  }

  /// Runs once the motion has stopped: apply a held page, then keep feeding
  /// pages while the reader stays parked near the end of the list.
  Future<void> _settleAfterScroll() async {
    if (!mounted) return;
    if (_moreStatus == _MoreStatus.held) {
      final held = _heldPage!;
      _heldPage = null;
      setState(() {
        _mergePage(held);
        _moreStatus = _MoreStatus.idle;
      });
    }
    // After the first page the list may not be built yet at this point (the
    // spinner shows instead), so the near-end check waits for the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_moreStatus == _MoreStatus.idle &&
          _page != null &&
          _page!.hasMore &&
          _nearEnd) {
        unawaited(_fetchNextPage());
      }
    });
  }

  Future<void> _load() async {
    final paragraph = _paragraph;
    if (paragraph == null || _loading) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await widget.loadComments(paragraph, null);
      if (!mounted) return;
      setState(() {
        _page = page;
        _loading = false;
      });
      unawaited(_settleAfterScroll());
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  Future<void> _fetchNextPage() async {
    final paragraph = _paragraph;
    final page = _page;
    if (paragraph == null || page == null || !page.hasMore) return;
    // failed means the retry button asked for this same page again.
    if (_moreStatus == _MoreStatus.fetching ||
        _moreStatus == _MoreStatus.held ||
        _loading) {
      return;
    }
    setState(() => _moreStatus = _MoreStatus.fetching);
    try {
      final next = await widget.loadComments(paragraph, '${page.nextOffset}');
      if (!mounted) return;
      if (Scrollable.recommendDeferredLoadingForContext(context) && _nearEnd) {
        // Still flinging fast: hold the rows so the append lands in an idle
        // frame. The spinner keeps turning as the "more coming" signal.
        setState(() {
          _heldPage = next;
          _moreStatus = _MoreStatus.held;
        });
        return;
      }
      setState(() {
        _mergePage(next);
        _moreStatus = _MoreStatus.idle;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _moreStatus = _MoreStatus.failed);
    }
  }

  /// Upstream pages never overlap, but a defensive merge keeps the list stable
  /// if the backend ever echoes the last item. Called inside setState.
  void _mergePage(BookCommentPage next) {
    final page = _page!;
    final seen = page.comments.map((c) => c.id).toSet();
    _page = BookCommentPage(
      comments: List.unmodifiable([
        ...page.comments,
        ...next.comments.where((c) => !seen.contains(c.id)),
      ]),
      totalCount: next.totalCount,
      hasMore: next.hasMore,
      nextOffset: next.nextOffset,
    );
  }

  @override
  Widget build(BuildContext context) {
    final total = (_page?.totalCount ?? 0) > 0
        ? _page!.totalCount
        : _paragraph?.count ?? 0;
    return SafeArea(
      top: false,
      child: Column(
        children: [
          SizedBox(
            height: 56,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 56),
                  child: Text(
                    '$total条评论',
                    key: const Key('reader-ideas-title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: _textColor,
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: IconButton(
                      key: const Key('reader-ideas-close'),
                      tooltip: '收起评论',
                      onPressed: () => Navigator.pop(context),
                      color: _textColor,
                      iconSize: 26,
                      icon: const Icon(LucideIcons.chevron_down),
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: IconButton(
                      key: const Key('reader-ideas-toggle-media'),
                      tooltip: _hideImages ? '显示头像和图片' : '隐藏头像和图片',
                      onPressed: _toggleHideImages,
                      color: _textColor,
                      iconSize: 22,
                      icon: Icon(
                        _hideImages ? LucideIcons.image_off : LucideIcons.image,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(child: _commentArea()),
        ],
      ),
    );
  }

  Widget _commentArea() {
    if (_loading) {
      return Center(
        child: SizedBox.square(
          dimension: 20,
          child: CircularProgressIndicator(strokeWidth: 2, color: _mutedColor),
        ),
      );
    }
    if (_failed) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('评论加载失败', style: TextStyle(color: _mutedColor, fontSize: 13)),
            TextButton(
              onPressed: _load,
              child: Text('重试', style: TextStyle(color: _textColor)),
            ),
          ],
        ),
      );
    }
    final comments = _page?.comments ?? const <BookComment>[];
    if (comments.isEmpty) {
      return Center(
        child: Text(
          _paragraph == null ? '本章还没有段评' : '暂无评论',
          style: TextStyle(color: _mutedColor, fontSize: 13),
        ),
      );
    }
    return NotificationListener<ScrollNotification>(
      onNotification: _onScrollNotification,
      child: ListView.builder(
        key: const Key('reader-ideas-comments'),
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
        // One extra footer slot while more pages exist or the last fetch failed.
        itemCount:
            comments.length +
            ((_page!.hasMore || _moreStatus == _MoreStatus.failed) ? 1 : 0),
        addAutomaticKeepAlives: false,
        itemBuilder: (context, index) {
          if (index >= comments.length) {
            return _moreFooter();
          }
          return _CommentRow(
            key: ValueKey((index, comments[index].id)),
            comment: comments[index],
            bookAuthorId: _authorId,
            textColor: _textColor,
            mutedColor: _mutedColor,
            hideImages: _hideImages,
            replyLoader: widget.replyLoader,
          );
        },
      ),
    );
  }

  /// Bottom slot: a thin spinner while the next page loads, a retry label when
  /// it failed, nothing when the paragraph is exhausted.
  Widget _moreFooter() {
    if (_moreStatus == _MoreStatus.fetching ||
        _moreStatus == _MoreStatus.held) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: SizedBox.square(
            dimension: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: _mutedColor,
            ),
          ),
        ),
      );
    }
    if (_moreStatus == _MoreStatus.failed) {
      return Center(
        child: TextButton(
          onPressed: () => unawaited(_fetchNextPage()),
          child: Text('加载失败，点击重试', style: TextStyle(color: _textColor)),
        ),
      );
    }
    return const SizedBox.shrink();
  }
}

/// Lifecycle of the next page request; see [_onScrollNotification].
enum _MoreStatus { idle, fetching, held, failed }

/// Avatar beside the name and body; date, reply and reactions below the body.
///
/// Tapping the reply counter expands that comment's replies in place. They load
/// on first tap only: a paragraph can carry many comments and most are never
/// expanded (issue #95).
class _CommentRow extends StatefulWidget {
  final BookComment comment;
  final Color textColor;
  final Color mutedColor;
  final Future<CommentReplyPage> Function(BookComment comment)? replyLoader;
  final String bookAuthorId;
  final bool hideImages;

  const _CommentRow({
    super.key,
    required this.comment,
    required this.bookAuthorId,
    required this.textColor,
    required this.mutedColor,
    this.hideImages = false,
    this.replyLoader,
  });

  @override
  State<_CommentRow> createState() => _CommentRowState();
}

class _CommentRowState extends State<_CommentRow> {
  CommentReplyPage? _replies;
  bool _expanded = false;
  bool _revealImages = false;
  final Set<String> _revealedReplyKeys = <String>{};

  @override
  void didUpdateWidget(_CommentRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.comment.id != widget.comment.id ||
        (!oldWidget.hideImages && widget.hideImages)) {
      _revealImages = false;
      _revealedReplyKeys.clear();
    }
  }

  bool _loading = false;
  bool _failed = false;

  BookComment get comment => widget.comment;
  Color get textColor => widget.textColor;
  Color get mutedColor => widget.mutedColor;

  /// Zero-reply comments get no collapsible footer (issue #173); the official
  /// list only appends one when replies remain.
  bool get _hasReplies => comment.replyCount > 0;

  Future<void> _toggleReplies() async {
    if (_loading) return;
    // A second tap collapses; the page is kept so reopening is instant.
    if (_replies != null) {
      setState(() => _expanded = !_expanded);
      return;
    }
    final loader = widget.replyLoader;
    if (loader == null || comment.id.isEmpty) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await loader(comment);
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = page.isEmpty;
        if (!_failed) {
          _replies = page;
          _expanded = true;
        }
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  /// Reply counter: tap to expand, chevron rotates with the state.
  ///
  /// The three labels follow the official state machine
  /// (`xt1/e0.java` `A2()`, driven by the holder's state):
  ///
  /// | 状态 | 文案 | 箭头 |
  /// | --- | --- | --- |
  /// | 可展开 | `展开%d条回复` (strings `b9g`) | 0° |
  /// | 已展开 | `收起` (strings `b9i`) | 180° |
  /// | 加载中 | `加载中` (strings `b9j`) | — |
  ///
  /// Without a loader it stays a plain count, exactly as before: an offline
  /// caller must not get a control that can only fail.
  Widget _replyCounter(TextStyle metaStyle) {
    final canOpen = widget.replyLoader != null && comment.id.isNotEmpty;
    final open = _expanded;
    final label = comment.replyCount;
    // 不可展开时保留原来的只读计数，不冒充「展开 N 条回复」。
    if (!canOpen) {
      return Text(
        label > 0 ? '回复 ${formatCount(label)}' : '回复',
        style: metaStyle,
      );
    }
    final text = _loading
        ? '加载中'
        : open
        ? '收起'
        : '展开 ${formatCount(label)} 条回复';
    return GestureDetector(
      key: ValueKey('reader_reply_toggle_${comment.id}'),
      behavior: HitTestBehavior.opaque,
      onTap: () => unawaited(_toggleReplies()),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text, style: metaStyle),
          const SizedBox(width: 2),
          // 官方是把同一个箭头旋转 0°/180°，这里用上下箭头等价表达。
          AnimatedRotation(
            turns: open ? 0.5 : 0,
            duration: const Duration(milliseconds: 160),
            child: Icon(LucideIcons.chevron_down, size: 13, color: mutedColor),
          ),
        ],
      ),
    );
  }

  Widget _avatarFallback() => ColoredBox(
    color: mutedColor.withValues(alpha: 0.12),
    child: Icon(LucideIcons.user, size: 18, color: mutedColor),
  );

  @override
  Widget build(BuildContext context) {
    final time = comment.paragraphTime();
    final metaStyle = TextStyle(color: mutedColor, fontSize: 12.5, height: 1.3);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!widget.hideImages) ...[
            ClipOval(
              child: SizedBox.square(
                dimension: 32,
                child: comment.userAvatar.isEmpty
                    ? _avatarFallback()
                    : Image.network(
                        comment.userAvatar,
                        fit: BoxFit.cover,
                        // The upstream serves 144px avatars for a 32dp slot;
                        // decode once at the display size instead of keeping
                        // full-size surfaces alive for every row.
                        cacheWidth:
                            (32 * MediaQuery.devicePixelRatioOf(context))
                                .round(),
                        gaplessPlayback: true,
                        filterQuality: FilterQuality.low,
                        frameBuilder: (context, child, frame, _) =>
                            frame == null ? _avatarFallback() : child,
                        errorBuilder: (context, _, _) => _avatarFallback(),
                      ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CommentByline(
                  name: Text(
                    comment.userName.isEmpty ? '读者' : comment.userName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: mutedColor,
                      fontSize: 14,
                      height: 1.3,
                    ),
                  ),
                  userId: comment.userId,
                  bookAuthorId: widget.bookAuthorId,
                  trailing: [
                    if (comment.authorLiked)
                      AuthorLikedBadge(
                        key: const ValueKey('reader_author_liked_badge'),
                        mutedColor: mutedColor,
                        minHeight: MediaQuery.textScalerOf(
                          context,
                        ).scale(14 * 1.3),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                if (comment.text.isNotEmpty)
                  CommentEmojiText(
                    text: comment.text,
                    style: TextStyle(
                      color: textColor,
                      fontSize: 16,
                      height: 1.5,
                    ),
                  ),
                if (comment.imageUrls.isNotEmpty) ...[
                  if (comment.text.isNotEmpty) const SizedBox(height: 8),
                  if (!widget.hideImages || _revealImages)
                    CommentImages(imageUrls: comment.imageUrls)
                  else
                    _HiddenImagesPlaceholder(
                      key: ValueKey('reader_ideas_hidden_images_${comment.id}'),
                      count: comment.imageUrls.length,
                      mutedColor: mutedColor,
                      onTap: () => setState(() => _revealImages = true),
                    ),
                ],
                if (_expanded && _replies != null) ...[
                  const SizedBox(height: 8),
                  _ReplyList(
                    page: _replies!,
                    comment: comment,
                    bookAuthorId: widget.bookAuthorId,
                    textColor: textColor,
                    mutedColor: mutedColor,
                    hideImages: widget.hideImages,
                    revealedReplyKeys: _revealedReplyKeys,
                    onRevealReplyImages: (replyKey) =>
                        setState(() => _revealedReplyKeys.add(replyKey)),
                  ),
                ],
                if (_failed) ...[
                  const SizedBox(height: 6),
                  Text(
                    '回复加载失败，点展开重试',
                    key: ValueKey('reader_reply_error_${comment.id}'),
                    style: TextStyle(color: mutedColor, fontSize: 12.5),
                  ),
                ],
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: 12,
                        runSpacing: 4,
                        children: [
                          if (time.isNotEmpty) Text(time, style: metaStyle),
                          if (_hasReplies) _replyCounter(metaStyle),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    // The backend exposes counts but no reaction writes. Keep
                    // these as read-only indicators, without fake tap handlers.
                    Semantics(
                      label: '${comment.diggCount}人点赞',
                      excludeSemantics: true,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(LucideIcons.heart, size: 20, color: mutedColor),
                          const SizedBox(width: 5),
                          Text(
                            comment.diggCount > 0
                                ? formatCount(comment.diggCount)
                                : '点赞',
                            style: metaStyle,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 24),
                    Icon(
                      LucideIcons.heart_crack,
                      size: 20,
                      color: mutedColor,
                      semanticLabel: '不喜欢',
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Read-only reply list under an expanded paragraph comment.
class _ReplyList extends StatelessWidget {
  final CommentReplyPage page;
  final BookComment comment;
  final String bookAuthorId;
  final Color textColor;
  final Color mutedColor;
  final bool hideImages;
  final Set<String> revealedReplyKeys;
  final ValueChanged<String> onRevealReplyImages;

  const _ReplyList({
    required this.page,
    required this.comment,
    required this.bookAuthorId,
    required this.textColor,
    required this.mutedColor,
    this.hideImages = false,
    this.revealedReplyKeys = const {},
    this.onRevealReplyImages = _ignoreReveal,
  });

  static void _ignoreReveal(String _) {}

  @override
  Widget build(BuildContext context) {
    if (page.isEmpty) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
      decoration: BoxDecoration(
        color: mutedColor.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < page.replies.length; i++)
            Builder(
              builder: (context) {
                final reply = page.replies[i];
                final replyKey = reply.id.isNotEmpty ? reply.id : 'idx_$i';
                return _ReplyTile(
                  reply: reply,
                  replyKey: replyKey,
                  bookAuthorId: bookAuthorId,
                  isThreadOwner:
                      page.threadOwnerId(comment) != null &&
                      reply.userId == page.threadOwnerId(comment),
                  targetLabel: reply.replyTargetLabel(
                    comment.userName,
                    commentAuthorId: comment.userId,
                    loadedReplies: page.replies,
                  ),
                  textColor: textColor,
                  mutedColor: mutedColor,
                  hideImages: hideImages,
                  imagesRevealed: revealedReplyKeys.contains(replyKey),
                  onRevealImages: () => onRevealReplyImages(replyKey),
                );
              },
            ),
          if (page.hasMore)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '仅显示部分回复',
                style: TextStyle(color: mutedColor, fontSize: 11.5),
              ),
            ),
        ],
      ),
    );
  }
}

class _ReplyTile extends StatelessWidget {
  final CommentReply reply;
  final String replyKey;
  final String bookAuthorId;
  final bool isThreadOwner;
  final String targetLabel;
  final Color textColor;
  final Color mutedColor;
  final bool hideImages;
  final bool imagesRevealed;
  final VoidCallback onRevealImages;

  const _ReplyTile({
    required this.reply,
    this.replyKey = '',
    this.bookAuthorId = '',
    this.isThreadOwner = false,
    this.targetLabel = '',
    required this.textColor,
    required this.mutedColor,
    this.hideImages = false,
    this.imagesRevealed = false,
    this.onRevealImages = _ignore,
  });

  static void _ignore() {}

  @override
  Widget build(BuildContext context) {
    final time = reply.relativeTime();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          RichText(
            text: TextSpan(
              style: TextStyle(color: textColor, fontSize: 13.5, height: 1.4),
              children: [
                TextSpan(
                  text: reply.userName.isEmpty ? '读者' : reply.userName,
                  style: TextStyle(
                    color: mutedColor,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (sameCommentAccount(reply.userId, bookAuthorId))
                  TextSpan(
                    text: '  本书作者',
                    style: TextStyle(color: HomePalette.accent, fontSize: 11),
                  ),
                if (isThreadOwner)
                  TextSpan(
                    text: '  楼主',
                    style: TextStyle(color: HomePalette.accent, fontSize: 11),
                  ),
                if (targetLabel.isNotEmpty)
                  TextSpan(
                    text: '  $targetLabel',
                    style: TextStyle(color: mutedColor, fontSize: 11.5),
                  ),
                if (time.isNotEmpty)
                  TextSpan(
                    text: '  $time',
                    style: TextStyle(color: mutedColor, fontSize: 11.5),
                  ),
                ...commentEmojiSpans('\n${reply.text}', fontSize: 13.5),
              ],
            ),
          ),
          if (reply.imageUrls.isNotEmpty) ...[
            const SizedBox(height: 6),
            if (!hideImages || imagesRevealed)
              CommentImages(imageUrls: reply.imageUrls)
            else
              _HiddenImagesPlaceholder(
                key: ValueKey('reader_ideas_hidden_reply_images_$replyKey'),
                count: reply.imageUrls.length,
                mutedColor: mutedColor,
                onTap: onRevealImages,
              ),
          ],
        ],
      ),
    );
  }
}

class _HiddenImagesPlaceholder extends StatelessWidget {
  final int count;
  final Color mutedColor;
  final VoidCallback onTap;

  const _HiddenImagesPlaceholder({
    super.key,
    required this.count,
    required this.mutedColor,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final label = '[$count 张图片已隐藏，点击查看]';
    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Text(
            label,
            style: TextStyle(color: mutedColor, fontSize: 13.5, height: 1.4),
          ),
        ),
      ),
    );
  }
}
