import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../services/app_update.dart';
import '../services/builtin_site_update.dart';
import '../services/hot_update.dart';
import '../services/hotpatch_dex.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import '../widgets/settings/settings_widgets.dart';

/// 软件更新页（魔蚁同步批 B8）：当前版本/最新版本两行，手动
/// 检查不受 24 小时节流；有更新时安卓可框内下载安装、非安卓
/// 打开发布页；强制更新显示红字与窗口日期。
///
/// 2026-12-16 用户令「软件版本里面那个更新自动热更新」：进页
/// 自动查整包+自动热更新（查补丁清单、下载落盘），热更新状态
/// 就摆在本页（当前补丁/检查中/已下载待重启+立即重启/已是
/// 最新），不用重装；此前热更新只有启动静默查、页面上看不见。
class AppUpdatePage extends StatefulWidget {
  const AppUpdatePage({
    super.key,
    this.checker,
    this.bridge,
    this.hotUpdate,
    this.builtinSiteUpdate,
  });

  final AppUpdateChecker? checker;
  final AppUpdateBridge? bridge;
  final HotUpdateService? hotUpdate;
  final BuiltinSiteUpdateService? builtinSiteUpdate;

  @override
  State<AppUpdatePage> createState() => _AppUpdatePageState();
}

class _AppUpdatePageState extends State<AppUpdatePage> {
  late final AppUpdateChecker _checker =
      widget.checker ?? AppUpdateChecker.instance;
  late final AppUpdateBridge _bridge =
      widget.bridge ?? AppUpdateBridge.instance;
  late final HotUpdateService _hot =
      widget.hotUpdate ?? HotUpdateService.instance;
  late final BuiltinSiteUpdateService _builtinSites =
      widget.builtinSiteUpdate ?? BuiltinSiteUpdateService.instance;

  AppVersion? _current;
  AppReleaseInfo? _latest;
  bool _checked = false;
  bool _busy = false;
  bool _downloading = false;
  int _received = 0;
  int _total = -1;
  String? _error;
  ResumableDownloader? _downloader;
  bool _downloaded = false;
  int? _dexVersion;

  bool get _isAndroid {
    try {
      return Platform.isAndroid;
    } catch (_) {
      return false;
    }
  }

  @override
  void initState() {
    super.initState();
    _hot.state.addListener(_onHotState);
    _builtinSites.state.addListener(_onHotState);
    _loadCurrent();
    HotPatchDex.ping().then((version) {
      if (mounted && version != null) {
        setState(() => _dexVersion = version);
      }
    });
    // 进页自动更新：整包查新版 + 热更新查补丁并自动下载落盘，
    // 用户不用再点检查；失败各自在本页明示、可点检查更新重试。
    _check();
    if (_hot.state.value.phase != HotUpdatePhase.restartRequired) {
      _hot.checkManually();
    }
    _builtinSites.checkManually();
  }

  void _onHotState() {
    if (mounted) setState(() {});
  }

  String get _hotSubtitle {
    final hot = _hot.state.value;
    final checked = hot.lastCheckedAt;
    final checkedText = checked == null
        ? ''
        : '\n上次自动检查 ${checked.hour.toString().padLeft(2, '0')}:${checked.minute.toString().padLeft(2, '0')}，仓库推送新补丁会自动后台下载';
    final latestText = hot.latestPatch == null
        ? ''
        : '，仓库最新补丁${hot.latestPatch}';
    final base = switch (hot.phase) {
      HotUpdatePhase.unavailable => '本平台不支持热更新',
      HotUpdatePhase.checking =>
        hot.message.startsWith('正在安装补丁')
            ? hot.message
            : hot.progressPercent == null
            ? '正在检查并下载补丁…'
            : '正在下载补丁 ${hot.progressPercent}%（${(hot.progressReceived / 1048576).toStringAsFixed(1)}/${(hot.progressTotal / 1048576).toStringAsFixed(1)} MB）',
      HotUpdatePhase.restartRequired =>
        '补丁${hot.nextPatch ?? ''} 已下载，重启软件即生效，不用重装（整包版本号不变）'
            '${hot.notes.isEmpty ? '' : '\n更新内容：${hot.notes}'}',
      HotUpdatePhase.failed =>
        hot.message.isEmpty ? '检查失败，正在自动重试换路（也可点检查更新）' : hot.message,
      // 延后态不许伪装已是最新（2026-12-27 截图当前86、
      // 仓库88却写已是最新）：有延后/待下载说明就照实摆，
      // 点检查更新手动真下载。
      HotUpdatePhase.upToDate =>
        hot.message.isNotEmpty && hot.message != '已是最新'
            ? '${hot.message}（当前补丁${hot.currentPatch ?? '基线'}$latestText），点检查更新立即下载'
            : hot.currentPatch == null
            ? '已是最新（基线原码$latestText）'
            : '已是最新（当前补丁${hot.currentPatch}$latestText）',
    };
    final dexText = _dexVersion == null
        ? ''
        : '\n原生 dex 热更新 v$_dexVersion 已生效（高刷/导航栏/书架多选扫描）';
    return '$base$dexText$checkedText';
  }

  String get _builtinSiteSubtitle {
    final sites = _builtinSites.state.value;
    return switch (sites.phase) {
      BuiltinSiteUpdatePhase.checking => '正在检查内置站点更新…',
      BuiltinSiteUpdatePhase.updated => sites.message,
      BuiltinSiteUpdatePhase.failed => '检查失败，点检查更新重试',
      BuiltinSiteUpdatePhase.upToDate =>
        sites.installedVersion == null
            ? '已是最新（随包站点，支持热更新）'
            : '已是最新（热更新 ${sites.stationCount ?? ''} 站）',
    };
  }

  Future<void> _loadCurrent() async {
    final version = await _checker.currentVersion();
    if (!mounted) return;
    setState(() => _current = version);
  }

  Future<void> _check() async {
    // 检查更新一钮三查：热补丁/内置站点热更新不受整包忙碌态挡。
    _hot.checkManually();
    _builtinSites.checkManually();
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final latest = await _checker.fetchLatest();
      if (!mounted) return;
      setState(() {
        _latest = latest;
        _checked = true;
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _checked = true;
        _busy = false;
        _error = '检查更新失败：${appUpdateErrorText(e)}';
      });
    }
  }

  Future<void> _downloadAndInstall() async {
    final latest = _latest;
    if (latest == null || _downloading) return;
    setState(() {
      _downloading = true;
      _error = null;
      _received = 0;
      _total = latest.apkSize ?? -1;
    });
    _downloader = ResumableDownloader();
    try {
      final file = await _checker.downloadApk(
        latest,
        downloader: _downloader,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            _received = received;
            if (total > 0) _total = total;
          });
        },
      );
      if (mounted) setState(() => _downloaded = true);
      final failure = await _bridge.installApk(file.path);
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = failure == null
            ? null
            : (failure.code == 'install_permission'
                  ? '请先允许本应用安装未知应用，然后回来重新点安装'
                  : failure.message);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = appUpdateErrorText(e);
      });
    }
  }

  @override
  void dispose() {
    _hot.state.removeListener(_onHotState);
    _builtinSites.state.removeListener(_onHotState);
    _downloader?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final current = _current;
    final latest = _latest;
    final hasUpdate =
        current != null && latest != null && latest.version > current;
    final force = hasUpdate
        ? isForceUpdate(current: current, latest: latest, now: DateTime.now())
        : false;
    // 整包不用安装走热更新（2026-12-21 用户令）：补丁目标版
    // 覆盖最新整包即内容已热更下发，主路是下载补丁/重启，
    // 手动下载安装只作可选；热更新没查完先查，不抢先装整包。
    final hotState = _hot.state.value;
    final route = wholePackageUpdateRoute(
      current: current,
      latest: latest,
      hotCoveredTargetVersionCode: hotState.coveredTargetVersionCode,
      hotCheckFinished:
          hotState.phase != HotUpdatePhase.checking &&
          hotState.lastCheckedAt != null,
    );
    final window = latest == null ? null : parseForceWindow(latest.notes);
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: settingsAppBar(context, title: '软件更新'),
      body: MoyiPageBackground(
        child: SafeArea(
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                children: [
                  SettingsGroupCard(
                    children: [
                      SettingsRow(
                        icon: LucideIcons.smartphone,
                        iconTile: true,
                        title: '当前版本',
                        subtitle: current == null
                            ? '读取中…'
                            : '${HotUpdateService.versionLabel(current.toString(), _hot.state.value.currentPatch, targetVersion: _hot.state.value.currentTargetVersion)}（构建 ${current.build}）',
                      ),
                      SettingsRow(
                        icon: LucideIcons.zap,
                        iconTile: true,
                        title: '热更新',
                        subtitle: _hotSubtitle,
                        trailing:
                            _hot.state.value.phase ==
                                HotUpdatePhase.restartRequired
                            ? FilledButton(
                                onPressed: () => _hot.restartNow(),
                                child: const Text('立即重启'),
                              )
                            : null,
                      ),
                      SettingsRow(
                        icon: LucideIcons.globe,
                        iconTile: true,
                        title: '内置站点',
                        subtitle: _builtinSiteSubtitle,
                      ),
                      SettingsRow(
                        icon: LucideIcons.download,
                        iconTile: true,
                        title: '最新版本',
                        subtitle: !_checked
                            ? '尚未检查'
                            : latest == null
                            ? '未获取到'
                            : hasUpdate
                            ? route == WholePackageUpdateRoute.hotUpdate
                                  ? '${latest.version}（${latest.tag}）· 已通过热更新下发，不用安装整包，重启生效'
                                  : route ==
                                        WholePackageUpdateRoute.checkHotFirst
                                  ? '${latest.version}（${latest.tag}）· 正在先查热更新，能热更就不用安装'
                                  : '${latest.version}（${latest.tag}）· 热更新暂未覆盖本版，可手动下载安装'
                            : '${latest.version}（${latest.tag}）· 已是最新',
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      FilledButton.icon(
                        onPressed: _busy || _downloading ? null : _check,
                        icon: const Icon(LucideIcons.refresh_cw, size: 18),
                        label: Text(_busy ? '检查中…' : '检查更新'),
                      ),
                      if (hasUpdate &&
                          route != WholePackageUpdateRoute.manualInstall)
                        FilledButton.icon(
                          onPressed:
                              hotState.phase == HotUpdatePhase.restartRequired
                              ? () => _hot.restartNow()
                              : hotState.phase == HotUpdatePhase.checking
                              ? null
                              : () => _hot.checkManually(),
                          icon: const Icon(LucideIcons.zap, size: 18),
                          label: Text(
                            hotState.phase == HotUpdatePhase.restartRequired
                                ? '立即重启生效（不用安装）'
                                : hotState.phase == HotUpdatePhase.checking
                                ? '正在热更新…'
                                : '热更新到 ${latest.version}（不用安装）',
                          ),
                        ),
                      // 手动下载安装恒显（2026-12-21 用户令要支持
                      // 手动下载可以安装）：最新版有安装包就给钮，
                      // 不以 hasUpdate 为门——补丁不改整包版本号，
                      // 没装整包时照实能手动下整包覆盖安装，同版
                      // 也能手动重装。
                      if (showManualDownloadInstall(
                        isAndroid: _isAndroid,
                        latest: latest,
                      ))
                        // 热更新已覆盖时手动安装降为可选次钮，
                        // 不再当主路；未覆盖/同版重装仍是主钮。
                        if (route == WholePackageUpdateRoute.hotUpdate)
                          OutlinedButton.icon(
                            onPressed: _downloading
                                ? null
                                : _downloadAndInstall,
                            icon: const Icon(LucideIcons.download, size: 18),
                            label: Text(
                              _downloading
                                  ? '下载中…'
                                  : '手动下载安装 ${latest!.version}（可选）',
                            ),
                          )
                        else
                          FilledButton.icon(
                            onPressed: _downloading
                                ? null
                                : _downloadAndInstall,
                            icon: const Icon(LucideIcons.download, size: 18),
                            label: Text(
                              _downloading
                                  ? '下载中…'
                                  : _downloaded
                                  ? '立即安装 ${latest!.version}'
                                  : hasUpdate
                                  ? '下载并安装 ${latest.version}'
                                  : '手动下载安装 ${latest!.version}',
                            ),
                          ),
                      // 不跳外部（2026-12-19 用户令 app 内更新）：
                      // 本版没带安装包就明示并给重新检查，不开浏览器。
                      if (hasUpdate && (!_isAndroid || !latest.hasApk))
                        FilledButton.icon(
                          onPressed: _busy ? null : _check,
                          icon: const Icon(LucideIcons.refresh_cw, size: 18),
                          label: const Text('安装包未就绪，重新检查'),
                        ),
                    ],
                  ),
                  if (_checked && !hasUpdate && _error == null) ...[
                    const SizedBox(height: 12),
                    Text(
                      '已是最新版本',
                      style: TextStyle(color: moyiMutedOnDark, fontSize: 13),
                    ),
                  ],
                  if (force) ...[
                    const SizedBox(height: 12),
                    Text(
                      '强制更新：请尽快完成更新，否则旧版本将无法继续使用。'
                      '${window?.after != null || window?.until != null ? '（${window?.after?.toString().split(' ').first ?? '…'} 至 ${window?.until?.toString().split(' ').first ?? '…'}）' : ''}',
                      style: const TextStyle(
                        color: Colors.redAccent,
                        fontSize: 13,
                      ),
                    ),
                  ],
                  if (hasUpdate && latest.notes.trim().isNotEmpty) ...[
                    const SizedBox(height: 16),
                    const SettingsSectionHeader(title: '更新说明'),
                    Text(
                      latest.notes.trim(),
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ],
                  if (_downloading || _received > 0) ...[
                    const SizedBox(height: 16),
                    LinearProgressIndicator(
                      value: _total > 0 ? _received / _total : null,
                      color: moyiGold,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _total > 0
                          ? '已下载 ${formatApkSize(_received)} / ${formatApkSize(_total)}'
                          : '已下载 ${formatApkSize(_received)}',
                      style: TextStyle(color: moyiMutedOnDark, fontSize: 12),
                    ),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      _error!,
                      style: const TextStyle(
                        color: Colors.redAccent,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
