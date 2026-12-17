/// 自动化离线控制台（网盘页签子页，2026-12-14 用户令
/// 「做到那个页签里」）：订阅/任务/重试都在这里；网盘
/// 多媒体播放首页保留不动，本页只是新增入口。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../actress/actress_javdb_image.dart';
import '../actress/actress_models.dart' show canonicalAvCodeKey;
import 'auto_offline.dart' show pickBestOfflineLink;
import 'mp_auto_offline.dart';
import 'mp_discover_sources.dart';

/// 发现列表取数（生产多磁力站混合按页取，测试注入假件）。
typedef MpDiscoverLoader = Future<List<MpDiscoverItem>> Function(int page);

/// 详情页取磁力（生产多源现查，测试注入假件）。
typedef MpMagnetLoader = Future<List<MpMagnetEntry>> Function(
    MpDiscoverItem item);

/// 删任务时一并删网盘远端离线任务（生产 115 task_del，
/// 测试注入假件）；回 null=没有远端可删（PikPak/未提交）。
typedef MpRemoteTaskDeleter = Future<bool?> Function(MpAutoTask task);

class MpAutoOfflinePage extends StatefulWidget {
  const MpAutoOfflinePage(
      {super.key, this.discoverLoader, this.runner, this.magnetLoader,
      this.remoteDeleter});
  final MpDiscoverLoader? discoverLoader;
  final MpMagnetLoader? magnetLoader;
  final MpRemoteTaskDeleter? remoteDeleter;

  /// 查新离线运行（生产自动化离线服务，测试注入假件免真网）。
  final Future<MpRunResult> Function()? runner;
  @override
  State<MpAutoOfflinePage> createState() => _MpAutoOfflinePageState();
}

class _MpAutoOfflinePageState extends State<MpAutoOfflinePage> {
  final _store = MpAutoOfflineStore.instance;
  var _running = false;
  String _note = '';
  // MP 网站版式：左边分类栏选类，右边视频/任务列表。
  String _category = '发现';
  List<MpDiscoverItem> _discover = const [];
  bool _discoverLoading = true;
  String _discoverError = '';
  int _discoverPage = 0;
  bool _discoverHasMore = true;
  bool _discoverLoadingMore = false;
  bool _autoAdvancing = false;
  bool _runQueued = false;
  final _rightScroll = ScrollController();

  @override
  void initState() {
    super.initState();
    unawaited(() async {
      // 先等账本加载完再判已订阅，否则进页全已订阅也认不
      // 出、自动翻页不触发。
      await _store.ensureLoaded();
      await _loadDiscover();
      await _maybeAutoAdvanceDiscover();
    }());
    // 滑到底自动翻页加载更多（按钮兜底）。
    _rightScroll.addListener(() {
      if (_category != '发现' || !_rightScroll.hasClients) return;
      final pos = _rightScroll.position;
      if (pos.pixels >= pos.maxScrollExtent - 400) {
        unawaited(() async {
          await _loadDiscover(more: true);
          await _maybeAutoAdvanceDiscover();
        }());
      }
    });
  }

  @override
  void dispose() {
    _rightScroll.dispose();
    super.dispose();
  }

  Future<bool> _loadDiscover({bool more = false}) async {
    if (more) {
      if (_discoverLoading || _discoverLoadingMore || !_discoverHasMore) {
        return false;
      }
      setState(() => _discoverLoadingMore = true);
    } else {
      setState(() { _discoverLoading = true; _discoverError = ''; });
    }
    final page = more ? _discoverPage + 1 : 1;
    try {
      final loader = widget.discoverLoader ?? MpMixedDiscover().loadPage;
      final movies = await loader(page);
      if (!mounted) return false;
      final fresh = [for (final m in movies) if (m.code.isNotEmpty) m];
      setState(() {
        var added = fresh.length;
        if (more) {
          final seen = {for (final m in _discover) m.codeKey};
          final news = [
            for (final m in fresh)
              if (!seen.contains(m.codeKey)) m,
          ];
          added = news.length;
          _discover = [..._discover, ...news];
        } else {
          _discover = fresh;
        }
        _discoverPage = page;
        // 空页/整页都是已见番号（站方忽略翻页参数回同一
        // 页）即到底，不无限翻。
        _discoverHasMore = added > 0;
        _discoverLoading = false;
        _discoverLoadingMore = false;
      });
      return true;
    } catch (_) {
      if (!mounted) return false;
      setState(() {
        _discoverLoading = false;
        _discoverLoadingMore = false;
        if (!more) _discoverError = '网站视频列表加载失败，点重试';
      });
      if (more) {
        setState(() => _note = '翻页加载失败，再点加载更多重试');
      }
      return false;
    }
  }

  /// 这张卡还能不能订阅：已订阅/已入库/离线中都算订完。
  bool _discoverDone(MpDiscoverItem m) =>
      _store.taskStatusForCode(m.code) == MpTaskStatus.ingested ||
      _store.taskStatusForCode(m.code) == MpTaskStatus.offlining ||
      _store.isSubscribed('code:${canonicalAvCodeKey(m.code)}');

  /// 第一页订阅完了自动翻页刷新（2026-12-15 用户令）：已
  /// 加载的卡全订完就自动加载下一页，直到出现能订的新卡
  /// 或到底；新卡按已订排最后口径自然排到前面，列表回顶
  /// 刷新。单次最多自动翻 10 页防站方空转，翻页失败停。
  Future<void> _maybeAutoAdvanceDiscover() async {
    if (_autoAdvancing || !mounted) return;
    _autoAdvancing = true;
    try {
      var pages = 0;
      while (mounted &&
          _category == '发现' &&
          _discover.isNotEmpty &&
          _discoverHasMore &&
          !_discoverLoading &&
          !_discoverLoadingMore &&
          _discover.every(_discoverDone) &&
          pages < 10) {
        pages++;
        if (!await _loadDiscover(more: true)) break;
      }
      if (pages == 0 || !mounted) return;
      if (_discover.any((m) => !_discoverDone(m))) {
        setState(() => _note = '已订阅完，自动翻页刷新');
        if (_rightScroll.hasClients) _rightScroll.jumpTo(0);
      } else if (_discoverHasMore) {
        setState(() => _note = '已自动翻 $pages 页仍全是已订阅，点加载更多继续');
      }
    } finally {
      _autoAdvancing = false;
    }
  }

  Future<void> _run() async {
    // 连点多张卡订阅：本轮跑完再补跑一轮带上新订阅，不并
    // 发重复跑、不拿「正在跑」盖掉结果提示。
    if (_running) {
      _runQueued = true;
      return;
    }
    _running = true;
    if (mounted) setState(() {});
    try {
      do {
        _runQueued = false;
        final r =
            await (widget.runner ?? MpAutoOfflineService.instance.runOnce)();
        if (!mounted) return;
        setState(() => _note = r.message);
      } while (_runQueued && mounted);
    } finally {
      _running = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _subscribeMovie(MpDiscoverItem m) async {
    final ok = await _store.subscribeCode(m.code,
        title: m.title, movieId: m.movieId, cover: m.cover);
    if (!ok) {
      if (mounted) setState(() => _note = '${m.code} 已离线成功入库，不重复订阅');
      return;
    }
    unawaited(_run());
    unawaited(_maybeAutoAdvanceDiscover());
  }

  /// 点卡进详情页（用户令）：详情里多源取磁力，订阅并
  /// 自动离线。回来后若这一页订完了自动翻页刷新。
  Future<void> _openDetail(MpDiscoverItem m) async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => MpDiscoverDetailPage(
        item: m,
        runner: widget.runner,
        magnetLoader: widget.magnetLoader,
      ),
    ));
    await _maybeAutoAdvanceDiscover();
  }

  Future<void> _addCode() async {
    final controller = TextEditingController();
    final code = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('订阅番号'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(hintText: '如 SONE-351'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('订阅'),
          ),
        ],
      ),
    );
    if (code == null || code.isEmpty) return;
    final ok = await _store.subscribeCode(code);
    if (!ok) {
      if (mounted) setState(() => _note = '$code 已离线成功入库，不重复订阅');
      return;
    }
    unawaited(_run());
    unawaited(_maybeAutoAdvanceDiscover());
  }

  Future<bool> _confirmDelete(String title, String content) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('mp-delete-confirm'),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  /// 远端删除结果拼进提示：115 删成/删不成如实说，
  /// PikPak 远端没接口明说只删了本地记录。
  String _remoteNote(List<bool?> results) {
    final done = results.where((e) => e == true).length;
    final failed = results.where((e) => e == false).length;
    final parts = <String>[
      if (done > 0) '115 远端任务一并删除 $done 条',
      if (failed > 0) '115 远端任务删除失败 $failed 条（远端可能还在）',
    ];
    return parts.isEmpty ? '' : '；${parts.join('，')}';
  }

  Future<List<bool?>> _deleteRemote(Iterable<MpAutoTask> tasks) async {
    final deleter = widget.remoteDeleter ??
        MpAutoOfflineService.instance.deleteRemoteTask;
    final results = <bool?>[];
    for (final t in tasks) {
      results.add(await deleter(t));
    }
    return results;
  }

  /// 删除离线任务（2026-12-15 用户令）：确认后先删 115
  /// 远端任务、再删本地账本（同番号重复行一并、对应订
  /// 阅关闭防复活）；已入库只删记录不删网盘文件。
  Future<void> _deleteTask(MpAutoTask t) async {
    final detail = switch (t.status) {
      MpTaskStatus.ingested => '只删这条记录和已入库标记，不删网盘里已入库的文件。',
      MpTaskStatus.offlining => t.provider == 'pan115'
          ? '115 远端离线任务一并删除，不再继续下载。'
          : '只删本地记录，PikPak 远端任务没有删除接口，可能还在下载。',
      _ => '删除后不再自动离线，对应番号订阅一并关闭；重新订阅可再离线。',
    };
    if (!await _confirmDelete(
        '删除离线任务？', '${t.code} ${t.title}\n当前状态：${t.status.label}\n$detail')) {
      return;
    }
    final sameCode = [
      for (final e in _store.tasks)
        if (t.codeKey.isNotEmpty ? e.codeKey == t.codeKey : e.id == t.id) e,
    ];
    final remote = await _deleteRemote(sameCode);
    final removed = await _store.deleteTask(t.id);
    if (!mounted) return;
    setState(() => _note =
        '已删除离线任务 ${t.code}${removed.length > 1 ? '（同番号 ${removed.length} 条）' : ''}'
        '${_remoteNote(remote)}');
  }

  /// 清空当前类任务（失败/等待攒一堆一键清）。
  Future<void> _clearTasks(List<MpAutoTask> tasks) async {
    final all = _category == '全部';
    if (!await _confirmDelete(
      all ? '清空全部离线任务？' : '清空「$_category」任务？',
      '共 ${tasks.length} 条。删除后不再自动离线，对应番号订阅一并关闭；'
      '已入库只删记录不删网盘文件，115 远端任务一并删除。',
    )) {
      return;
    }
    final remote = await _deleteRemote(tasks);
    final removed = await _store.deleteTasks(
      status: all
          ? null
          : MpTaskStatus.values.firstWhere((e) => e.label == _category),
    );
    if (!mounted) return;
    setState(() => _note =
        '已清空${all ? '全部' : '「$_category」'}离线任务 ${removed.length} 条'
        '${_remoteNote(remote)}');
  }

  Future<void> _deleteSub(MpSubscription sub) async {
    if (!await _confirmDelete('删除订阅？',
        '${sub.name}\n删除后不再查新自动离线；已有的离线任务保留，'
        '要删去任务列表里删。')) {
      return;
    }
    await _store.deleteSubscription(sub.key);
    if (!mounted) return;
    setState(() => _note = '已删除订阅 ${sub.name}');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('自动化离线'),
        actions: [
          IconButton(
            tooltip: '订阅番号',
            icon: const Icon(Icons.add),
            onPressed: _addCode,
          ),
          IconButton(
            tooltip: '立即查新离线',
            icon: _running
                ? const SizedBox(
                    width: 20, height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh),
            onPressed: _running ? null : _run,
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: _store,
        builder: (context, _) {
          final cats = <String>[
            '发现', '全部', '等待', '离线中', '已入库', '失败', '订阅',
          ];
          int countOf(String c) => switch (c) {
            '发现' => _discover.length,
            '订阅' => _store.subs.where((e) => e.enabled).length,
            '全部' => _store.tasks.length,
            _ => _store.tasks.where((t) => t.status.label == c).length,
          };
          final tasks = _category == '全部'
              ? _store.tasks
              : _store.tasks
                  .where((t) => t.status.label == _category).toList();
          // 已入库/已订阅/离线中不置顶排最后（用户令），
          // 其余保原序；自动翻页来的新卡自然排到前面。
          final discoverOrdered = [
            for (final m in _discover)
              if (!_discoverDone(m)) m,
            for (final m in _discover)
              if (_discoverDone(m)) m,
          ];
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 左边分类栏（MP 网站版式）。
              SizedBox(
                width: 76,
                child: ListView(
                  key: const ValueKey('mp-auto-left-categories'),
                  children: [
                    for (final c in cats)
                      ListTile(
                        key: ValueKey('mp-cat-$c'),
                        dense: true,
                        contentPadding:
                            const EdgeInsets.symmetric(horizontal: 8),
                        selected: _category == c,
                        title: Text(c, style: const TextStyle(fontSize: 13)),
                        trailing: Text('${countOf(c)}',
                            style: const TextStyle(fontSize: 12)),
                        onTap: () {
                          setState(() => _category = c);
                          if (c == '发现') {
                            unawaited(_maybeAutoAdvanceDiscover());
                          }
                        },
                      ),
                  ],
                ),
              ),
              const VerticalDivider(width: 1),
              // 右边视频/任务列表。
              Expanded(
                child: ListView(
                  controller: _rightScroll,
                  key: const ValueKey('mp-auto-right-list'),
                  padding: const EdgeInsets.all(12),
                  children: [
                    const Text(
                      '订阅女优/番号自动离线（115/PikPak，额度 1500、'
                      '按番号去重），完成清广告、刮削分类入库私发通知你。'
                      '发磁力给段德自动建任务。没登录网盘先备磁力。',
                    ),
                    if (_note.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(_note, key: const ValueKey('mp-auto-note')),
                    ],
                    const SizedBox(height: 12),
                    if (_category == '发现') ...[
                      const Text('多磁力站混合最新视频（JavDB/JavPK/1wk/LTXlib），点卡进详情取磁力订阅自动离线；一页订完自动翻页刷新'),
                      const SizedBox(height: 8),
                      if (_discoverLoading)
                        const Center(child: CircularProgressIndicator())
                      else if (_discoverError.isNotEmpty) ...[
                        Text(_discoverError,
                            key: const ValueKey('mp-discover-error')),
                        TextButton(
                          key: const ValueKey('mp-discover-retry'),
                          onPressed: _loadDiscover,
                          child: const Text('重试'),
                        ),
                      ] else if (_discover.isEmpty)
                        const Text('暂无可订阅视频')
                      else
                        GridView.builder(
                          shrinkWrap: true,
                          physics: const NeverScrollableScrollPhysics(),
                          gridDelegate:
                              const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 2,
                            crossAxisSpacing: 8,
                            mainAxisSpacing: 8,
                            childAspectRatio: 0.62,
                          ),
                          itemCount: discoverOrdered.length,
                          itemBuilder: (context, i) {
                            final m = discoverOrdered[i];
                            final subscribed = _store.isSubscribed(
                                'code:${canonicalAvCodeKey(m.code)}');
                            // 已订阅离线成功标记（用户令）：任务
                            // 状态优先于订阅账本，已入库/离线中
                            // 打标记且不给重复订阅入口。
                            final taskStatus =
                                _store.taskStatusForCode(m.code);
                            final ingested =
                                taskStatus == MpTaskStatus.ingested;
                            final offlining =
                                taskStatus == MpTaskStatus.offlining;
                            return Card(
                              margin: EdgeInsets.zero,
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                key: ValueKey('mp-discover-${m.code}'),
                                onTap: () => _openDetail(m),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Expanded(
                                      child: Stack(
                                        fit: StackFit.expand,
                                        children: [
                                          m.cover.isEmpty &&
                                                  m.fallbackCover.isEmpty
                                              ? const Icon(Icons.movie,
                                                  size: 40)
                                              : ActressNetImage(
                                                  url: m.cover,
                                                  fallbackUrl:
                                                      m.fallbackCover,
                                                ),
                                          if (ingested || offlining)
                                            Positioned(
                                              top: 6, left: 6,
                                              child: Container(
                                                key: ValueKey(
                                                    'mp-badge-${m.code}'),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                        horizontal: 8,
                                                        vertical: 3),
                                                decoration: BoxDecoration(
                                                  color: ingested
                                                      ? Colors.green
                                                          .withValues(
                                                              alpha: 0.9)
                                                      : Colors.orange
                                                          .withValues(
                                                              alpha: 0.9),
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                          10),
                                                ),
                                                child: Text(
                                                  ingested
                                                      ? '✓ 已入库'
                                                      : '离线中',
                                                  style: const TextStyle(
                                                      color: Colors.white,
                                                      fontSize: 11,
                                                      fontWeight:
                                                          FontWeight.bold),
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                    Padding(
                                      padding: const EdgeInsets.all(8),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            m.title.isEmpty ? m.code : m.title,
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                                fontSize: 13),
                                          ),
                                          const SizedBox(height: 4),
                                          Text(
                                            '${m.code}'
                                            '${m.releaseDate.isEmpty ? '' : ' · ${m.releaseDate}'}'
                                            '${m.hasCnsub ? ' · 中字' : ''}'
                                            '${m.magnetsCount > 0 ? ' · 磁力${m.magnetsCount}条' : ''}',
                                            style: const TextStyle(
                                                fontSize: 11),
                                          ),
                                          if (m.sourceText.isNotEmpty)
                                            Text('来源：${m.sourceText}',
                                                style: const TextStyle(
                                                    fontSize: 11)),
                                          const SizedBox(height: 6),
                                          SizedBox(
                                            width: double.infinity,
                                            child: ingested
                                                ? FilledButton(
                                                    key: ValueKey(
                                                        'mp-ingested-${m.code}'),
                                                    onPressed: null,
                                                    child: const Text(
                                                        '已入库'),
                                                  )
                                                : offlining
                                                    ? FilledButton(
                                                        key: ValueKey(
                                                            'mp-offlining-${m.code}'),
                                                        onPressed: null,
                                                        child: const Text(
                                                            '离线中'),
                                                      )
                                                    : subscribed
                                                        ? const Text('已订阅',
                                                            textAlign:
                                                                TextAlign
                                                                    .center)
                                                        : FilledButton(
                                                            key: ValueKey(
                                                                'mp-subscribe-${m.code}'),
                                                            onPressed: () =>
                                                                _subscribeMovie(
                                                                    m),
                                                            child: const Text(
                                                                '订阅'),
                                                          ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      if (_discover.isNotEmpty && _discoverHasMore)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: _discoverLoadingMore
                              ? const Center(
                                  child: CircularProgressIndicator())
                              : OutlinedButton(
                                  key: const ValueKey('mp-discover-more'),
                                  onPressed: () async {
                                    await _loadDiscover(more: true);
                                    await _maybeAutoAdvanceDiscover();
                                  },
                                  child: const Text('加载更多'),
                                ),
                        )
                      else if (_discover.isNotEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 8),
                          child: Center(child: Text('到底了')),
                        ),
                    ] else if (_category == '订阅') ...[
                      if (_store.subs.isEmpty)
                        const Text('暂无订阅：女优页点「订阅自动化」，或右上角订阅番号'),
                      for (final sub in _store.subs)
                        ListTile(
                          key: ValueKey('mp-sub-${sub.key}'),
                          title: Text(sub.name),
                          subtitle: Text(sub.kind == MpSubKind.actress
                              ? '女优订阅 · 新作品自动离线'
                              : _store.isIngestedCode(sub.code)
                                  ? '番号订阅 · ${sub.code} · ✓ 已入库'
                                  : '番号订阅 · ${sub.code}'),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Switch(
                                value: sub.enabled &&
                                    !_store.isIngestedCode(sub.code),
                                onChanged: _store.isIngestedCode(sub.code)
                                    ? null
                                    : (_) async {
                                  if (sub.kind == MpSubKind.actress) {
                                    await _store.toggleActress(
                                        personId: sub.personId,
                                        name: sub.name);
                                  } else {
                                    await _store.toggleCode(sub.code,
                                        title: sub.name);
                                  }
                                },
                              ),
                              IconButton(
                                key: ValueKey('mp-delete-sub-${sub.key}'),
                                tooltip: '删除订阅',
                                icon: const Icon(Icons.delete_outline),
                                onPressed: () => _deleteSub(sub),
                              ),
                            ],
                          ),
                        ),
                    ] else ...[
                      Row(
                        children: [
                          Text(
                            '离线在途 ${_store.tasks.where((t) => t.status == MpTaskStatus.offlining).length}/1500'
                            ' · 累计提交 ${_store.submittedTotal}',
                          ),
                          const Spacer(),
                          if (tasks.isNotEmpty)
                            TextButton.icon(
                              key: const ValueKey('mp-clear-tasks'),
                              onPressed: () => _clearTasks(tasks),
                              icon: const Icon(Icons.delete_sweep_outlined,
                                  size: 18),
                              label: Text(
                                  _category == '全部' ? '清空全部' : '清空本类'),
                            ),
                        ],
                      ),
                      if (tasks.isEmpty) const Text('暂无任务'),
                      for (final t in tasks)
                        ListTile(
                          key: ValueKey('mp-task-${t.id}'),
                          leading: t.cover.isEmpty
                              ? Icon(switch (t.status) {
                                  MpTaskStatus.waiting => Icons.schedule,
                                  MpTaskStatus.offlining =>
                                    Icons.cloud_download,
                                  MpTaskStatus.ingested =>
                                    Icons.check_circle,
                                  MpTaskStatus.failed =>
                                    Icons.error_outline,
                                })
                              : SizedBox(
                                  width: 44, height: 60,
                                  child: ActressNetImage(url: t.cover)),
                          title: Text(t.title, maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                            '${t.code} · ${t.status.label}'
                            '${t.message.isEmpty ? '' : ' · ${t.message}'}',
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (t.status == MpTaskStatus.failed)
                                TextButton(
                                  onPressed: () async {
                                    await _store.retryTask(t.id);
                                    unawaited(_run());
                                  },
                                  child: const Text('重试'),
                                ),
                              IconButton(
                                key: ValueKey('mp-delete-${t.id}'),
                                tooltip: '删除离线任务',
                                icon: const Icon(Icons.delete_outline),
                                onPressed: () => _deleteTask(t),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 发现卡片详情页（2026-12-15 用户令）：进页多源获取
/// 磁力（本地库/JavDB/LTXlib/JavPK/1wk 带来源显示），
/// 点「订阅并自动离线」优选一条磁力落等待任务并立即跑
/// 自动化离线提交 115/PikPak；暂无磁力也订阅，后台查
/// 新等磁力出现自动补链离线。
class MpDiscoverDetailPage extends StatefulWidget {
  const MpDiscoverDetailPage({
    super.key, required this.item, this.runner, this.magnetLoader,
  });
  final MpDiscoverItem item;
  final Future<MpRunResult> Function()? runner;
  final MpMagnetLoader? magnetLoader;
  @override
  State<MpDiscoverDetailPage> createState() => _MpDiscoverDetailPageState();
}

class _MpDiscoverDetailPageState extends State<MpDiscoverDetailPage> {
  final _store = MpAutoOfflineStore.instance;
  List<MpMagnetEntry>? _magnets;
  String _error = '';
  String _note = '';
  bool _subscribing = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadMagnets());
  }

  Future<void> _loadMagnets() async {
    setState(() { _magnets = null; _error = ''; });
    try {
      final loader = widget.magnetLoader ??
          (MpDiscoverItem item) => MpAutoOfflineService.instance
              .magnetsForDiscover(item.code, movieId: item.movieId);
      final magnets = await loader(widget.item);
      if (!mounted) return;
      setState(() => _magnets = magnets);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _magnets = const [];
        _error = '磁力获取失败，订阅后后台自动查新补磁力';
      });
    }
  }

  Future<void> _subscribe() async {
    if (_subscribing) return;
    setState(() => _subscribing = true);
    final item = widget.item;
    final best = pickBestOfflineLink([
      for (final e in _magnets ?? const <MpMagnetEntry>[])
        (name: e.name, url: e.url),
    ]);
    final ok = await _store.subscribeCodeWithMagnet(
      item.code, title: item.title, movieId: item.movieId,
      cover: item.cover, link: best?.url ?? '',
      links: [for (final e in _magnets ?? const <MpMagnetEntry>[]) e.url],
    );
    if (!ok) {
      if (!mounted) return;
      setState(() {
        _subscribing = false;
        _note = '已离线成功入库，不重复订阅';
      });
      return;
    }
    final r = await (widget.runner ??
        MpAutoOfflineService.instance.runOnce)();
    if (!mounted) return;
    setState(() {
      _subscribing = false;
      _note = best == null
          ? '已订阅，暂无磁力，后台查新出现自动离线'
          : '已订阅并自动离线：${r.message}';
    });
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    return Scaffold(
      appBar: AppBar(title: Text(item.code)),
      body: ListenableBuilder(
        listenable: _store,
        builder: (context, _) {
          final subscribed = _store.isSubscribed(
              'code:${canonicalAvCodeKey(item.code)}');
          final taskStatus = _store.taskStatusForCode(item.code);
          final ingested = taskStatus == MpTaskStatus.ingested;
          final offlining = taskStatus == MpTaskStatus.offlining;
          final magnets = _magnets;
          return ListView(
            key: const ValueKey('mp-detail-list'),
            padding: const EdgeInsets.all(12),
            children: [
              if (item.cover.isNotEmpty || item.fallbackCover.isNotEmpty)
                SizedBox(
                  height: 220,
                  child: ActressNetImage(
                    url: item.cover, fallbackUrl: item.fallbackCover),
                ),
              const SizedBox(height: 12),
              Text(item.title.isEmpty ? item.code : item.title,
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Text('${item.code}'
                  '${item.releaseDate.isEmpty ? '' : ' · ${item.releaseDate}'}'
                  '${item.hasCnsub ? ' · 中字' : ''}'
                  '${item.sourceText.isEmpty ? '' : ' · 来源：${item.sourceText}'}'),
              const SizedBox(height: 16),
              const Text('磁力（多源获取）',
                  style: TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              if (magnets == null)
                const Row(children: [
                  SizedBox(width: 18, height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2)),
                  SizedBox(width: 8),
                  Text('正在多源获取磁力…'),
                ])
              else if (magnets.isEmpty)
                Text(_error.isEmpty
                    ? '暂无磁力，订阅后后台查新、磁力出现自动离线'
                    : _error)
              else
                for (final e in magnets)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.link),
                    title: Text(e.name, maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    subtitle: Text('${e.source}'
                        '${e.sizeLabel.isEmpty ? '' : ' · ${e.sizeLabel}'}'),
                  ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: ingested && !_subscribing
                    ? const FilledButton(
                        key: ValueKey('mp-detail-ingested'),
                        onPressed: null,
                        child: Text('✓ 已入库（离线成功）'))
                    : offlining && !_subscribing
                        ? const FilledButton(
                            key: ValueKey('mp-detail-offlining'),
                            onPressed: null, child: Text('离线中'))
                        : subscribed && !_subscribing
                            ? const FilledButton(
                                key: ValueKey('mp-detail-subscribed'),
                                onPressed: null, child: Text('已订阅'))
                            : FilledButton(
                                key: const ValueKey('mp-detail-subscribe'),
                                onPressed:
                                    _subscribing ? null : _subscribe,
                                child: Text(_subscribing
                                    ? '订阅离线中…'
                                    : '订阅并自动离线'),
                              ),
              ),
              if (_note.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(_note, key: const ValueKey('mp-detail-note')),
              ],
            ],
          );
        },
      ),
    );
  }
}
