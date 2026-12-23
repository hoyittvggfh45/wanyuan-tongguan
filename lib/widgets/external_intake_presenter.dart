import 'dart:async';

import 'package:flutter/material.dart';

import '../pages/site_browse_page.dart';
import '../services/external_file_intake.dart';
import '../services/music_mini_player.dart';
import 'package:fqapp/widgets/xp/xp_dialog.dart';
import 'xp/xp_window_kit.dart';

/// 外部打开导入的呈现协调（导入核查第二卷）：把原生层送来的
/// 文件（冷启动兜底取＋运行中推送两路）排队逐个交给
/// [ExternalFileIntakeService] 分流落账，并给用户一次中文结果
/// （进度框＋结果框，与切站弹窗导入流同款深色框面）。
/// py 站例外（2026-12-16 用户令）：导入成功直接打开该站浏览页
/// （站已在服务层置顶到站点列表最前），不弹结果框拦路。
/// vpm 模块例外（2026-12-23 用户令「vpm要外部分享打开」）：
/// 装完直接切顶部核心模块区内嵌打开该模块，不跳转页面、
/// 不弹结果框拦路。
///
/// 去重口径收在这里一处：同一个本地路径在本进程里只处理一次
/// （冷启动时推送与兜底取可能拿到同一份），处理完通知原生侧
/// 清待处理项。绑定在主程序根组件首帧后做一次（main.dart），
/// 绑定本身幂等，重复调用直接返回。
class ExternalIntakePresenter {
  ExternalIntakePresenter._();

  static final ExternalIntakePresenter instance = ExternalIntakePresenter._();

  GlobalKey<NavigatorState>? _navigatorKey;
  final Set<String> _handledKeys = <String>{};
  final List<Map<String, dynamic>> _queue = <Map<String, dynamic>>[];
  bool _draining = false;

  /// 绑定导航键并接上两路来源：原生推送（运行中点开文件）与
  /// 启动兜底取（冷启动点开文件拉起 App）。非安卓环境两路都
  /// 自然静默。
  void bind(GlobalKey<NavigatorState> navigatorKey) {
    if (_navigatorKey != null) return;
    _navigatorKey = navigatorKey;
    ExternalFileIntakeChannel.setPushHandler(_enqueue);
    unawaited(_takePending());
  }

  Future<void> _takePending() async {
    final payload = await ExternalFileIntakeChannel.takePendingFile();
    if (payload != null) _enqueue(payload);
  }

  bool _enqueue(Map<String, dynamic> payload) {
    // 去重键：本地路径优先（同一文件两路送达时路径相同）；
    // 读取失败的推送没有路径，用原名＋错误兜底成键。
    final key =
        (payload['path'] as String?) ??
        'error:${payload['name'] ?? ''}:${payload['error'] ?? ''}';
    if (!_handledKeys.add(key)) return false;
    _queue.add(payload);
    unawaited(_drain());
    return true;
  }

  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    try {
      while (true) {
        while (_queue.isNotEmpty) {
          final payload = _queue.removeAt(0);
          try {
            await _present(payload);
          } finally {
            await ExternalFileIntakeChannel.clearPendingFile(
              path: payload['path'] as String?,
            );
          }
        }
        // 冷启动多文件分享：推送可能赶在监听注册之前，原生
        // 队列里还压着后续文件，排空后补取队首继续；取到
        // 已处理过的（清队失败）就停，不空转。
        final pending = await ExternalFileIntakeChannel.takePendingFile();
        if (pending == null || !_enqueue(pending)) break;
      }
    } finally {
      _draining = false;
    }
  }

  Future<void> _present(Map<String, dynamic> payload) async {
    final context = await _waitForContext();
    if (context == null) return;
    final name = (payload['name'] as String?) ?? '外部文件';
    final path = payload['path'] as String?;
    final readError = payload['error'] as String?;
    final ExternalIntakeResult result;
    if (path == null || readError != null) {
      result = ExternalIntakeResult(
        fileName: name,
        ok: false,
        message: readError ?? '读取外部文件失败',
      );
    } else {
      final navigator = Navigator.of(context);
      unawaited(
        showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => XpAlertDialog(
            key: const ValueKey('external-intake-progress-dialog'),
            content: Row(
              children: [
                CircularProgressIndicator(color: XpPalette.iconAccent),
                const SizedBox(width: 16),
                Expanded(
                  child: Text(
                    '正在导入：$name',
                    style: const TextStyle(fontSize: 14),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      try {
        result = await ExternalFileIntakeService.instance.importFile(
          name: name,
          path: path,
        );
      } finally {
        navigator.pop();
      }
    }
    if (!context.mounted) return;
    if (result.shouldAutoOpenVpmModule) {
      // 外部 .vpm：装完直接打开——先退回根界面（分享进来时
      // 可能压着详情/播放页，不退会把模块区盖在下面），再切
      // 首页顶部核心模块区内嵌展开，不推新页面。
      Navigator.of(context).popUntil((route) => route.isFirst);
      MusicMiniPlayerController.instance.requestInlineTab(
        result.openVpmModuleId!,
        result.openVpmModuleName ?? result.fileName,
      );
      return;
    }
    if (result.shouldAutoOpenSite) {
      // 外部 py 站：导完直接进该站（分类/列表），返回后站点
      // 列表里它已置顶。通用浏览页与站源管理「浏览」同页，
      // 小说/漫画/听书 py 点卡照常分流进阅读器。
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => SiteBrowsePage(
            siteId: result.openSiteId!,
            siteName: result.openSiteName ?? result.fileName,
          ),
        ),
      );
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => XpAlertDialog(
        key: const ValueKey('external-intake-result-dialog'),
        title: Text(
          result.ok ? '导入完成' : '导入失败',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        content: Text(
          '文件：${result.fileName}\n${result.message}',
          style: const TextStyle(fontSize: 14),
        ),
        actions: [
          TextButton(
            key: const ValueKey('external-intake-result-ok'),
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  /// 等导航键有上下文（冷启动首帧前后推送可能先到）：最多
  /// 等约 10 秒，等不到就放弃这次呈现（文件不重复处理，
  /// 待处理项仍会被清掉，避免下次启动又弹同一份）。
  Future<BuildContext?> _waitForContext() async {
    for (var i = 0; i < 50; i++) {
      final context = _navigatorKey?.currentContext;
      if (context != null) return context;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return null;
  }
}
