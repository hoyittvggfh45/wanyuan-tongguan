/// Replies to a book review, from `/api/v1/comments/{id}/replies`.
///
/// The endpoint requires all three of `comment_id`, `group_id` and `book_id`;
/// omitting any of them answers 400. Each entry nests its body under `Common`
/// (capital C), like the paragraph-comment service.
///
/// Note: why replies need a separate call — see
/// .agents/notes/implemented/feature/2026-09-11-discovery-pages.md
library;

import 'book_comment.dart';
import 'comment_identity.dart';
import 'comment_image.dart';

class CommentReply {
  const CommentReply({
    this.id = '',
    this.text = '',
    this.imageUrls = const [],
    this.userName = '',
    this.userId = '',
    this.replyToUserId = '',
    this.replyToReplyId = '',
    this.userAvatar = '',
    this.diggCount = 0,
    this.createdAt,
  });

  final String id;
  final String text;
  final List<String> imageUrls;
  final String userName;
  final String userId;
  final String replyToUserId;
  final String replyToReplyId;
  final String userAvatar;
  final int diggCount;
  final DateTime? createdAt;

  bool get isEmpty => text.trim().isEmpty && imageUrls.isEmpty;

  /// Whether this reply was written by the thread's commenter (楼主).
  /// (Upstream 34f85ef61c + 5c61ca7167 + f0062b63db, sync30.)
  bool isByCommenter(BookComment comment) {
    if (sameCommentAccount(userId, comment.userId)) return true;
    // Legacy paragraph lists can mask the poster's ID while replies use
    // numeric IDs. Only a masked parent may fall back to identical nickname
    // and private avatar; two explicit accounts never get overridden.
    if (!isMaskedCommentAccount(comment.userId) ||
        !isNumericCommentAccount(userId) ||
        userName.isEmpty ||
        userName != comment.userName) {
      return false;
    }
    final avatar = _avatarAsset(userAvatar);
    return avatar != null && avatar == _avatarAsset(comment.userAvatar);
  }

  // Signed CDN URLs vary in host, size suffix and query. Require the same
  // full resource path with a content key, and reject shared default-avatar
  // paths (e.g. /img/novel-static/<32hex>, /tos-cn-i-0000/<32hex>).
  static final _avatarKey = RegExp(r'/[a-fA-F0-9]{32}$');
  static final _sharedAvatarPath = RegExp(
    r'/(?:novel-static|tos-cn-i-0000|static|default|placeholder)/',
    caseSensitive: false,
  );

  static String? _avatarAsset(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasAuthority || uri.scheme != 'https') return null;
    final path = uri.normalizePath().path.split('~').first;
    if (!_avatarKey.hasMatch(path) || _sharedAvatarPath.hasMatch(path)) {
      return null;
    }
    return path;
  }

  /// 「回复 @某人」 label when this reply targets a specific account.
  String replyTargetLabel(
    String commentAuthor, {
    String commentAuthorId = '',
    List<CommentReply> loadedReplies = const [],
  }) {
    if (replyToReplyId.isEmpty && replyToUserId.isEmpty) return '';
    if (commentAccountId(replyToUserId).isNotEmpty) {
      if (sameCommentAccount(replyToUserId, commentAuthorId) &&
          commentAuthor.trim().isNotEmpty) {
        return '回复 @${commentAuthor.trim()}';
      }
      for (final reply in loadedReplies) {
        if (sameCommentAccount(reply.userId, replyToUserId) &&
            reply.userName.trim().isNotEmpty) {
          return '回复 @${reply.userName.trim()}';
        }
      }
    }
    return '';
  }

  /// Relative publish time, matching the review list.
  String relativeTime({DateTime? now}) {
    final created = createdAt;
    if (created == null) return '';
    final seconds = (now ?? DateTime.now()).difference(created).inSeconds;
    if (seconds < 60) return '刚刚';
    if (seconds < 3600) return '${seconds ~/ 60}分钟前';
    if (seconds < 86400) return '${seconds ~/ 3600}小时前';
    if (seconds < 86400 * 30) return '${seconds ~/ 86400}天前';
    if (seconds < 86400 * 365) return '${seconds ~/ (86400 * 30)}个月前';
    return '${seconds ~/ (86400 * 365)}年前';
  }

  static CommentReply? fromRaw(dynamic raw) {
    if (raw is! Map) return null;
    final common = raw['Common'] ?? raw['common'];
    if (common is! Map) return null;
    final content = common['content'];
    final text = content is Map ? _string(content['text']) : '';
    final imageList = content is Map ? content['image_data_list'] : null;
    final imageUrls = parseCommentImageUrls(
      imageList is Map ? imageList['image_data'] : null,
    );
    if (text.isEmpty && imageUrls.isEmpty) return null;
    final user = common['user_info'];
    final base = user is Map ? user['base_info'] : null;
    final baseMap = base is Map ? base : const {};
    final stat = raw['stat'];
    final statMap = stat is Map ? stat : const {};
    return CommentReply(
      id: _string(raw['reply_id']),
      text: text,
      imageUrls: imageUrls,
      userName: _string(baseMap['user_name']),
      userId: commentUserId(baseMap, user is Map ? user : const {}),
      replyToUserId: _replyToUserId(raw),
      replyToReplyId: _string(raw['reply_to_reply_id']),
      userAvatar: parseCommentAvatarUrl(baseMap['user_avatar']),
      diggCount: _int(statMap['digg_count']),
      createdAt: _timestamp(common['create_timestamp']),
    );
  }
}

/// A page of replies plus whether more remain.
class CommentReplyPage {
  const CommentReplyPage({
    this.replies = const [],
    this.totalCount = 0,
    this.hasMore = false,
    this.cursor = '',
  });

  static const empty = CommentReplyPage();

  final List<CommentReply> replies;
  final int totalCount;
  final bool hasMore;
  final String cursor;

  bool get isEmpty => replies.isEmpty;
  bool get isNotEmpty => replies.isNotEmpty;

  /// A later page may reveal that two accounts share a display profile.
  /// In that case only a direct account match can establish ownership.
  String? threadOwnerId(BookComment comment) {
    String? candidate;
    var ambiguous = false;
    for (final reply in replies) {
      if (!reply.isByCommenter(comment)) continue;
      final accountId = commentAccountId(reply.userId);
      if (sameCommentAccount(reply.userId, comment.userId)) return accountId;
      if (candidate != null && !sameCommentAccount(candidate, accountId)) {
        ambiguous = true;
      }
      candidate = accountId;
    }
    return ambiguous ? null : candidate;
  }

  String get headerLabel => totalCount > 0 ? '共 $totalCount 条回复' : '回复';

  static CommentReplyPage fromPayload(Map<String, dynamic> payload) {
    final code = payload['code'];
    if (code != null && code != 0 && code != 200) return empty;
    final envelope = payload['data'];
    final data = envelope is Map && envelope['data'] is Map
        ? envelope['data']
        : envelope;
    if (data is! Map) return empty;
    final replies = <CommentReply>[];
    final raw = data['reply_list'] ?? data['data_list'];
    if (raw is List) {
      for (final entry in raw) {
        final reply = CommentReply.fromRaw(
          entry is Map ? entry['reply'] ?? entry : entry,
        );
        if (reply != null) replies.add(reply);
      }
    }
    // 短剧使用 common_list_info，小说旧接口使用 comment_list_info。
    final info = data['common_list_info'] ?? data['comment_list_info'];
    final infoMap = info is Map ? info : const {};
    return CommentReplyPage(
      replies: List.unmodifiable(replies),
      totalCount: _int(infoMap['total']),
      hasMore: infoMap['has_more'] == true,
      cursor: _string(infoMap['cursor']),
    );
  }
}

String _replyToUserId(dynamic raw) {
  if (raw is! Map) return '';
  final target = raw['reply_to_user_info'];
  if (target is! Map) return '';
  final user = target['user_info'];
  final userMap = user is Map ? user : target;
  final base = userMap['base_info'];
  final baseMap = base is Map ? base : const {};
  return commentUserId(baseMap, userMap);
}

String _string(dynamic value) => value == null ? '' : '$value'.trim();

int _int(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.isFinite ? value.toInt() : 0;
  if (value is String) return int.tryParse(value.trim()) ?? 0;
  return 0;
}

/// Seconds upstream; milliseconds tolerated.
DateTime? _timestamp(dynamic value) {
  final raw = value is int ? value : int.tryParse('$value');
  if (raw == null || raw <= 0) return null;
  final milliseconds = raw > 100000000000 ? raw : raw * 1000;
  if (milliseconds > 8640000000000000) return null;
  return DateTime.fromMillisecondsSinceEpoch(milliseconds);
}
