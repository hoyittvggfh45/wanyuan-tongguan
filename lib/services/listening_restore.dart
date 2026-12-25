import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 听书进程被杀后的重启恢复标记（用户 2026-12-25 05:47 报
/// 「听书还是会重启返回首页还是没有修复」）。
///
/// 此前两层防护（预览让路、补丁延后）只能降低被杀概率，进程
/// 一旦真被系统/卓易通容器杀掉，冷启动一律回首页、听书会话
/// 无影无踪，用户看到的就是「重启返回首页」。本标记在听书
/// 真正在播时周期落盘（与进度保存同拍），暂停/关闭/出错时
/// 清掉；冷启动发现标记还在且新鲜，说明上一进程是在播状态
/// 下没的（被杀/崩溃），自动回听书页按保存进度续播，不再
/// 把人丢回首页。正常暂停后退出、手动关闭都不会触发。
///
/// 防崩溃循环：标记带上次自动恢复时刻，恢复后短时间内又死，
/// 下次只亮胶囊不自动开页，避免听书一开就崩、崩了又自动开
/// 的死循环。
class ListeningRestoreMarker {
  const ListeningRestoreMarker({
    required this.bookId,
    required this.atMs,
    this.restoredAtMs,
  });

  final String bookId;

  /// 最后一次确认在播的时刻（毫秒）。
  final int atMs;

  /// 上一次冷启动自动恢复的时刻（毫秒），没恢复过为 null。
  final int? restoredAtMs;

  Map<String, Object?> toJson() => {
    'bookId': bookId,
    'atMs': atMs,
    if (restoredAtMs != null) 'restoredAtMs': restoredAtMs,
  };

  static ListeningRestoreMarker? parse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final bookId = '${map['bookId'] ?? ''}';
      final atMs = (map['atMs'] as num?)?.toInt() ?? 0;
      if (bookId.isEmpty || atMs <= 0) return null;
      return ListeningRestoreMarker(
        bookId: bookId,
        atMs: atMs,
        restoredAtMs: (map['restoredAtMs'] as num?)?.toInt(),
      );
    } catch (_) {
      return null;
    }
  }
}

/// 冷启动是否应自动回听书页续播。纯判定便于单测：
/// - 标记缺失/书对不上/太旧（超过 [freshWindow]）不恢复；
/// - 上次恢复后 [loopGuardWindow] 内又死，不再自动开（防循环）。
bool shouldAutoRestoreListening(
  ListeningRestoreMarker? marker, {
  required String recentBookId,
  required int nowMs,
  // 6 小时：切桌面后 Dart 心跳可能被容器冻结、标记停在切走
  // 那一拍，声音却一直在播；旧口径 2 小时，听久了重新打开
  // 就只剩首页（2026-12-26 问题一）。暂停/关闭会清标记，
  // 放宽窗口不会把正常停下的会话误拉起来。
  Duration freshWindow = const Duration(hours: 6),
  Duration loopGuardWindow = const Duration(minutes: 15),
}) {
  if (marker == null || marker.bookId != recentBookId) return false;
  final age = nowMs - marker.atMs;
  if (age < 0 || age > freshWindow.inMilliseconds) return false;
  final restoredAt = marker.restoredAtMs;
  // 防崩溃循环只拦「恢复后没听几分钟就又死」：恢复后真听
  // 了五分钟以上再被杀不是开页就崩，旧口径 15 分钟内一律
  // 不恢复，用户听一段时间被杀、自动回来、再听一段时间又
  // 被杀就只剩首页（三报）。听够 2 分钟即放行再恢复。
  if (restoredAt != null &&
      nowMs - restoredAt < loopGuardWindow.inMilliseconds &&
      marker.atMs - restoredAt < const Duration(minutes: 2).inMilliseconds) {
    return false;
  }
  return true;
}

/// 回前台是否应把听书页带回前台（2026-12-26 问题一：听书
/// 时返回桌面，听着听着重新打开软件进的是首页不是听书界面）。
///
/// 进程没死、会话还在时旧口径回前台什么都不做：导航被容器
/// 重置到首页、或切走时听书页本就是当前页，回来都停在首页，
/// 用户再手动进听书页又容易起第二路声音。判定：
/// - 会话不在播（暂停/关闭/听完）不带页，不打扰；
/// - 听书页已经是当前页不用带；
/// - 切走时听书页是当前页，回来必须还是它（导航被重置也
///   恢复），与切走时长无关；
/// - 切走时不在听书页（边听边逛首页）只在后台听满
///   [longBackground] 后才带页，短暂切出去回消息不拽人。
bool shouldRestoreListeningPageOnResume({
  required bool sessionActive,
  required bool wantPlay,
  required bool pageCurrent,
  required bool pageWasCurrent,
  required Duration backgrounded,
  Duration longBackground = const Duration(seconds: 60),
}) {
  if (!sessionActive || !wantPlay || pageCurrent) return false;
  return pageWasCurrent || backgrounded >= longBackground;
}

class ListeningRestoreStore {
  ListeningRestoreStore._();
  static final ListeningRestoreStore instance = ListeningRestoreStore._();

  static const _key = 'listening_restore_marker_v1';

  /// 在播心跳落标记。保留既有 restoredAtMs（同书时），
  /// 崩溃循环守卫才数得准。失败静默：标记是恢复兜底，
  /// 不能反过来打断播放。
  Future<void> markPlaying(String bookId, {int? nowMs}) async {
    if (bookId.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final existing = ListeningRestoreMarker.parse(prefs.getString(_key));
      final marker = ListeningRestoreMarker(
        bookId: bookId,
        atMs: nowMs ?? DateTime.now().millisecondsSinceEpoch,
        restoredAtMs: existing != null && existing.bookId == bookId
            ? existing.restoredAtMs
            : null,
      );
      await prefs.setString(_key, jsonEncode(marker.toJson()));
    } catch (_) {}
  }

  /// 暂停/关闭/出错：正常停下不留标记，冷启动不自动开页。
  Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key);
    } catch (_) {}
  }

  Future<ListeningRestoreMarker?> read() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return ListeningRestoreMarker.parse(prefs.getString(_key));
    } catch (_) {
      return null;
    }
  }

  /// 决定自动恢复时先把恢复时刻写回标记再开页：恢复后立刻
  /// 又被杀，下次冷启动靠 restoredAtMs 拦住死循环。
  Future<void> markRestored(ListeningRestoreMarker marker, {int? nowMs}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final updated = ListeningRestoreMarker(
        bookId: marker.bookId,
        atMs: marker.atMs,
        restoredAtMs: nowMs ?? DateTime.now().millisecondsSinceEpoch,
      );
      await prefs.setString(_key, jsonEncode(updated.toJson()));
    } catch (_) {}
  }
}
