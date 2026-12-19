import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/local_source_scan.dart';
import '../services/public_folder.dart';
import '../services/site_detect_batch.dart';
import '../services/site_recycle_bin.dart';
import '../services/source_detect.dart';
import '../services/source_purge.dart';
import '../services/source_registry.dart';

/// 源检测页（2026-12-19 用户令照源检测工具图融合，自研实现）：
/// 有效性/风险双检、全量四步链式（分类→列表→详情→取流播放，
/// 取流成功才算可用）/快速跳过联网、并发与参数可调、检测概览、
/// 工具（筛选导出/风险导出/手动导入/跳过清单/运行日志/尾巴规则）、
/// 设置（扫描路径默认 MYTV）。范围含壳内内置源、插件市场源、
/// 导入源与手机目录本地源文件；失败删除：判死多轮复核后卸载
/// （域名通播放不通同样判死删除），本地源文件可直接删。
class SourceDetectPage extends StatefulWidget {
  const SourceDetectPage({super.key, this.initialTargets, this.autoStart = false});

  /// 站点列表入口传入的本站点目标集；非空时同款界面只检这批站，
  /// 本地目录仍可从范围里单选，不混进「全部」。
  final List<SourceEntry>? initialTargets;

  /// 站点列表一键检测点开即跑；站源管理入口保持手动点「立即检测」。
  final bool autoStart;
  @override
  State<SourceDetectPage> createState() => _SourceDetectPageState();
}

enum _Tab { detect, tools, settings }
enum _Scope { all, builtin, market, imported, local }

const _red = Color(0xFFC0392B);
const _ink = Color(0xFF22304A);
const _muted = Color(0xFF7A8799);
const _green = Color(0xFF2E9E5B);
const _amber = Color(0xFFE08A00);

class _SourceDetectPageState extends State<SourceDetectPage> {
  _Tab _tab = _Tab.detect;
  bool _riskMode = false;
  bool _fullMode = true;
  _Scope _scope = _Scope.all;
  List<SourceEntry> _entries = const [];
  List<LocalSourceFile> _localFiles = const [];
  final Map<String, DetectOutcome> _results = {};
  final Set<String> _skipped = {};
  final List<String> _logs = [];
  bool _loading = true;
  bool _running = false;
  bool _cancel = false;
  bool _ownsResultsRunning = false;
  final Set<String> _removedIds = {};
  final List<SourceEntry> _sessionImported = [];
  int _doneCount = 0;
  String _current = '';
  String _query = '';
  DetectState? _stateFilter;
  // 参数（设置页可调，落盘）
  int _concurrency = 16;
  int _stepTimeoutSec = 10;
  double _slowSec = 8;
  String _keyword = '影';
  bool _verifyPlay = true;
  bool _httpProbe = true;
  List<String> _scanRoots = const ['/storage/emulated/0/MYTV'];
  List<String> _tailRules = const ['-终极完美', '终极完美', '-副本', '_副本', '副本'];

  @override
  void initState() {
    super.initState();
    unawaited(_init());
  }

  Future<void> _init() async {
    final prefs = await SharedPreferences.getInstance();
    _concurrency = prefs.getInt('srcdetect_concurrency') ?? 16;
    _stepTimeoutSec = prefs.getInt('srcdetect_timeout') ?? 10;
    _slowSec = prefs.getDouble('srcdetect_slow') ?? 8;
    _keyword = prefs.getString('srcdetect_keyword') ?? '影';
    _verifyPlay = prefs.getBool('srcdetect_verify') ?? true;
    _httpProbe = prefs.getBool('srcdetect_http') ?? true;
    _scanRoots = prefs.getStringList('srcdetect_roots') ?? _scanRoots;
    _tailRules = prefs.getStringList('srcdetect_tail') ?? _tailRules;
    _skipped.addAll(prefs.getStringList('srcdetect_skipped') ?? const []);
    await SiteDetectResults.instance.load();
    await _loadSources(scanLocal: widget.initialTargets == null);
    if (widget.autoStart && mounted) unawaited(_start());
  }

  @override
  void dispose() {
    _cancel = true;
    if (_ownsResultsRunning) {
      _ownsResultsRunning = false;
      SiteDetectResults.instance.running.value = false;
      SiteDetectResults.instance.progress.value = (done: 0, total: 0, name: '');
    }
    super.dispose();
  }

  Future<void> _savePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('srcdetect_concurrency', _concurrency);
    await prefs.setInt('srcdetect_timeout', _stepTimeoutSec);
    await prefs.setDouble('srcdetect_slow', _slowSec);
    await prefs.setString('srcdetect_keyword', _keyword);
    await prefs.setBool('srcdetect_verify', _verifyPlay);
    await prefs.setBool('srcdetect_http', _httpProbe);
    await prefs.setStringList('srcdetect_roots', _scanRoots);
    await prefs.setStringList('srcdetect_tail', _tailRules);
    await prefs.setStringList('srcdetect_skipped', _skipped.toList());
  }

  void _log(String line) {
    _logs.insert(0, '${DateTime.now().toString().substring(11, 19)} $line');
    if (_logs.length > 200) _logs.removeLast();
  }

  Future<void> _loadSources({bool scanLocal = false}) async {
    try {
      await SourceRegistry.instance.load();
      await SiteRecycleBin.instance.load();
    } catch (_) {}
    final recycled = SiteRecycleBin.instance.ids;
    final initial = widget.initialTargets;
    final List<SourceEntry> list;
    if (initial != null) {
      // 站点列表入口只检传入这批站，刷新/删除后不扩成全部登记源；
      // 本页手动导入的新源追加进来，其余登记源不混入。
      final seen = <String>{};
      list = [
        for (final e in [...initial, ..._sessionImported])
          if (seen.add(e.id) &&
              !recycled.contains(e.id) &&
              !_removedIds.contains(e.id))
            e,
      ];
    } else {
      list = <SourceEntry>[
        for (final e in SourceRegistry.instance.custom)
          if (!recycled.contains(e.id) && !_removedIds.contains(e.id)) e,
      ]..sort((a, b) => a.name.compareTo(b.name));
    }
    var locals = _localFiles;
    if (scanLocal) locals = await scanLocalSources(_scanRoots);
    if (!mounted) return;
    setState(() {
      _entries = list;
      _localFiles = locals;
      _loading = false;
    });
    _log('扫描完成：登记源 ${list.length}，本地源文件 ${locals.length}');
  }

  List<SourceEntry> get _scopedEntries => switch (_scope) {
        _Scope.all => _entries,
        _Scope.builtin => [for (final e in _entries) if (siteZoneOfEntry(e) == 'builtin') e],
        _Scope.market => [for (final e in _entries) if (siteZoneOfEntry(e) == 'plugin') e],
        _Scope.imported => [for (final e in _entries) if (siteZoneOfEntry(e) == 'import') e],
        _Scope.local => const [],
      };

  bool get _includeLocal => _scope == _Scope.local || (_scope == _Scope.all && widget.initialTargets == null);
  int get _totalTargets => _scopedEntries.length + (_includeLocal ? _localFiles.length : 0);
  int _countOf(DetectState s) => _results.values.where((r) => r.state == s).length;
  int get _highRisk => _results.values.where((r) => r.risk?.band == DetectLevel.high).length;

  Future<void> _start() async {
    if (_running || _totalTargets == 0) return;
    if (SiteDetectResults.instance.running.value) {
      _toast('已有检测在跑，先等它跑完');
      return;
    }
    setState(() {
      _running = true;
      _cancel = false;
      _doneCount = 0;
      _results.clear();
    });
    final entries = _scopedEntries.where((e) => !_skipped.contains(e.id)).toList();
    final locals = _includeLocal ? _localFiles.where((f) => !_skipped.contains(f.id)).toList() : <LocalSourceFile>[];
    var index = 0;
    var completed = 0;
    final total = entries.length + locals.length;
    _ownsResultsRunning = true;
    SiteDetectResults.instance.running.value = true;
    SiteDetectResults.instance.progress.value = (done: 0, total: total, name: '');
    Future<void> worker() async {
      while (!_cancel) {
        final i = index++;
        if (i >= total) return;
        DetectOutcome outcome;
        String name;
        if (i < entries.length) {
          final entry = entries[i];
          name = entry.name;
          try {
            outcome = await SourceDetectService.detect(
              entry,
              deep: _fullMode,
              withRisk: true,
              verifyPlay: _fullMode && _verifyPlay,
              keyword: _keyword.trim().isEmpty ? '影' : _keyword.trim(),
              stepTimeout: Duration(seconds: _stepTimeoutSec),
            );
          } catch (error) {
            outcome = _outcome(entry.id, entry.name, entry.kind.label, DetectState.none, '检测异常：$error');
          }
        } else {
          final file = locals[i - entries.length];
          name = file.name;
          outcome = await _detectLocal(file);
        }
        if (i < entries.length) {
          await SiteDetectResults.instance.record(outcome);
        }
        completed++;
        SiteDetectResults.instance.progress.value =
            (done: completed, total: total, name: name);
        if (!mounted) return;
        setState(() {
          _results[outcome.siteId] = outcome;
          _doneCount = completed;
          _current = name;
        });
      }
    }

    final lanes = math.min(_concurrency, math.max(1, total));
    await Future.wait([for (var i = 0; i < lanes; i++) worker()]);
    await SiteDetectResults.instance.flush();
    if (_ownsResultsRunning) {
      _ownsResultsRunning = false;
      SiteDetectResults.instance.running.value = false;
      SiteDetectResults.instance.progress.value = (done: 0, total: 0, name: '');
    }
    if (!mounted) return;
    setState(() {
      _running = false;
      _current = '';
    });
    _log('检测完成：可用 ${_countOf(DetectState.ok)} 部分 ${_countOf(DetectState.part)} 失效 ${_countOf(DetectState.dead)}');
  }

  DetectOutcome _outcome(String id, String name, String kind, DetectState state, String detail) =>
      DetectOutcome(siteId: id, name: name, kindLabel: kind, state: state, passed: 0, total: 4, detail: detail, ms: 0, steps: const []);

  /// 本地源文件检测：已登记同路径的走登记源全链；未登记的做
  /// 结构+域名探测（域名不通判失效可删，通了标部分待导入验播放）。
  Future<DetectOutcome> _detectLocal(LocalSourceFile file) async {
    final registered = _entries.where((e) => e.extra['path'] == file.path).firstOrNull;
    if (registered != null) {
      try {
        final r = await SourceDetectService.detect(registered,
            deep: _fullMode, withRisk: true, verifyPlay: _fullMode && _verifyPlay,
            keyword: _keyword, stepTimeout: Duration(seconds: _stepTimeoutSec));
        return DetectOutcome(siteId: file.id, name: file.name, kindLabel: '本地${file.ext}',
            state: r.state, passed: r.passed, total: r.total, detail: r.detail, ms: r.ms, steps: r.steps, risk: r.risk, failReason: r.failReason);
      } catch (_) {}
    }
    final watch = Stopwatch()..start();
    try {
      final text = await File(file.path).readAsString();
      if (text.trim().isEmpty) {
        return _outcome(file.id, file.name, '本地${file.ext}', DetectState.dead, '检测失败：文件为空');
      }
      final url = RegExp(r'https?://[A-Za-z0-9.\-]+').firstMatch(text)?.group(0);
      if (url == null || !_httpProbe || !_fullMode) {
        return _outcome(file.id, file.name, '本地${file.ext}', DetectState.part, '部分：结构已验，未导入验播放');
      }
      final client = HttpClient()..connectionTimeout = Duration(seconds: _stepTimeoutSec);
      try {
        final req = await client.getUrl(Uri.parse(url)).timeout(Duration(seconds: _stepTimeoutSec));
        req.headers.set(HttpHeaders.userAgentHeader, 'Mozilla/5.0');
        final resp = await req.close().timeout(Duration(seconds: _stepTimeoutSec));
        await resp.drain<void>();
        watch.stop();
        final ok = resp.statusCode < 500;
        return DetectOutcome(siteId: file.id, name: file.name, kindLabel: '本地${file.ext}',
            state: ok ? DetectState.part : DetectState.dead, passed: ok ? 3 : 1, total: 4,
            detail: ok ? '部分：域名通 HTTP ${resp.statusCode}，未导入验播放' : '检测失败：域名 HTTP ${resp.statusCode}',
            ms: watch.elapsedMilliseconds, steps: const []);
      } finally {
        client.close(force: true);
      }
    } catch (error) {
      return _outcome(file.id, file.name, '本地${file.ext}', DetectState.dead, '检测失败：域名不通 $error');
    }
  }

  /// 失败删除：登记源多轮复核判死卸载（域名通播放不通同样删，
  /// 盾挡/未判不删）；本地源文件失效直接删文件。
  Future<void> _purgeFailed() async {
    if (_running) return;
    final deadEntries = [
      for (final e in _scopedEntries)
        if (_results[e.id]?.state == DetectState.dead) e,
    ];
    final deadLocals = [
      for (final f in _localFiles)
        if (_results[f.id]?.state == DetectState.dead) f,
    ];
    if (deadEntries.isEmpty && deadLocals.isEmpty) {
      _toast('没有失效源可删，先跑检测');
      return;
    }
    setState(() => _running = true);
    var removedLocal = 0;
    for (final f in deadLocals) {
      if (await deleteLocalSource(f.path, _scanRoots)) {
        removedLocal++;
        _results.remove(f.id);
        _log('删除本地源文件 ${f.path}');
      }
    }
    String summary = '本地源文件删除 $removedLocal 个';
    if (deadEntries.isNotEmpty) {
      final report = await SourcePurgeService.run(deadEntries, isCancelled: () => _cancel,
          onProgress: (done, total, name) {
        if (mounted) setState(() => _current = name);
      });
      summary += '\n${report.summaryText}';
      for (final site in report.deleted) {
        _results.remove(site.entry.id);
        _removedIds.add(site.entry.id);
      }
      await SiteDetectResults.instance
          .removeRecords(report.deleted.map((site) => site.entry.id));
    }
    await _loadSources(scanLocal: true);
    if (!mounted) return;
    setState(() => _running = false);
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('失败删除报告'),
        content: SingleChildScrollView(child: Text(summary, style: const TextStyle(fontSize: 13))),
        actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('知道了'))],
      ),
    );
  }

  Future<void> _deleteOne(String id) async {
    if (id.startsWith('local:')) {
      final path = id.substring(6);
      if (await deleteLocalSource(path, _scanRoots)) {
        _log('删除本地源文件 $path');
        _results.remove(id);
        await _loadSources(scanLocal: true);
        _toast('已删除源文件');
      } else {
        _toast('删除失败：不在扫描目录内或无权限');
      }
      return;
    }
    await SourceRegistry.instance.uninstallSiteEntry(id);
    _removedIds.add(id);
    await SiteDetectResults.instance.removeRecords([id]);
    _results.remove(id);
    await _loadSources();
    _toast('已卸载该源');
  }

  Future<void> _export({required bool riskOnly}) async {
    if (_results.isEmpty) {
      _toast('还没有结果可导出，先跑一次检测');
      return;
    }
    try {
      final root = await PublicFolder.publicRoot();
      final dir = Directory('$root/源检测');
      if (!await dir.exists()) await dir.create(recursive: true);
      final stamp = DateTime.now().toString().replaceAll(RegExp(r'[^0-9]'), '').substring(0, 14);
      final rows = [
        for (final r in _results.values)
          if (!riskOnly || r.risk != null) r.toJson(),
      ];
      final file = File('${dir.path}/${riskOnly ? '风险源' : '筛选源'}_$stamp.json');
      await file.writeAsString(const JsonEncoder.withIndent('  ').convert({
        'generatedAt': stamp, 'total': rows.length,
        'ok': _countOf(DetectState.ok), 'part': _countOf(DetectState.part),
        'dead': _countOf(DetectState.dead), 'highRisk': _highRisk, 'results': rows,
      }));
      _toast('已导出到 源检测/${file.uri.pathSegments.last}');
      _log('导出 ${file.path}');
    } catch (error) {
      _toast('导出失败：$error');
    }
  }

  Future<void> _manualImport() async {
    try {
      final files = await openFiles(acceptedTypeGroups: const [
        XTypeGroup(label: '源文件', extensions: ['py', 'json', 'js', 'php', 'html', 'm3u', 'txt']),
      ]);
      if (files.isEmpty) return;
      var imported = 0;
      for (final f in files) {
        if (f.path.toLowerCase().endsWith('.py')) {
          final entry = await SourceRegistry.instance.addPyImport(
              stripTailRules(f.name.replaceAll(RegExp(r'\.py$'), ''), _tailRules),
              await File(f.path).readAsString(),
              downloadPath: f.path);
          _sessionImported.add(entry);
          imported++;
        }
      }
      await _loadSources(scanLocal: true);
      _toast('手动导入完成：py 源 $imported 个已登记，其余进本地扫描');
      _log('手动导入 ${files.length} 个文件，登记 py $imported');
    } catch (error) {
      _toast('导入失败：$error');
    }
  }

  void _toast(String m) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), duration: const Duration(seconds: 2)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF2F5FA),
      body: SafeArea(
        child: Column(children: [
          _titleBar(),
          Expanded(child: _loading
              ? const Center(child: CircularProgressIndicator())
              : switch (_tab) {
                  _Tab.detect => _detectBody(),
                  _Tab.tools => _toolsBody(),
                  _Tab.settings => _settingsBody(),
                }),
          _bottomNav(),
        ]),
      ),
    );
  }

  Widget _titleBar() => Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
        child: Row(children: [
          IconButton(onPressed: () => Navigator.maybePop(context), icon: const Icon(Icons.arrow_back, color: _ink)),
          const Spacer(),
          Column(children: [
            const Text('源检测', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: _ink)),
            Text(_running ? '正在检测 $_doneCount/$_totalTargets 个源…' : '共 $_totalTargets 个源 · 登记 ${_entries.length} · 本地 ${_localFiles.length}',
                style: const TextStyle(fontSize: 12, color: _muted)),
          ]),
          const Spacer(),
          IconButton(tooltip: '重新扫描', onPressed: () => _loadSources(scanLocal: true), icon: const Icon(Icons.refresh, color: _ink)),
        ]),
      );

  Widget _card({required Widget child, EdgeInsets? padding}) => Container(
        margin: const EdgeInsets.fromLTRB(14, 6, 14, 6),
        padding: padding ?? const EdgeInsets.all(14),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.05), blurRadius: 12, offset: const Offset(0, 4))]),
        child: child,
      );

  Widget _detectBody() {
    final rows = _visibleRows();
    return ListView(children: [
      _card(child: Row(children: [
        Expanded(child: _bigToggle('⚡ 有效性检测', !_riskMode, () => setState(() => _riskMode = false))),
        const SizedBox(width: 10),
        Expanded(child: _bigToggle('🛡 风险检测', _riskMode, () => setState(() => _riskMode = true))),
      ])),
      _card(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('检测范围', style: TextStyle(fontWeight: FontWeight.w700, color: _ink)),
        const SizedBox(height: 10),
        Wrap(spacing: 8, runSpacing: 8, children: [
          _chip('全部 $_totalTargets', _scope == _Scope.all, () => setState(() => _scope = _Scope.all)),
          _chip('内置 ${_entries.where((e) => siteZoneOfEntry(e) == 'builtin').length}', _scope == _Scope.builtin, () => setState(() => _scope = _Scope.builtin)),
          _chip('插件市场 ${_entries.where((e) => siteZoneOfEntry(e) == 'plugin').length}', _scope == _Scope.market, () => setState(() => _scope = _Scope.market)),
          _chip('导入 ${_entries.where((e) => siteZoneOfEntry(e) == 'import').length}', _scope == _Scope.imported, () => setState(() => _scope = _Scope.imported)),
          _chip('本地目录 ${_localFiles.length}', _scope == _Scope.local, () => setState(() => _scope = _Scope.local)),
        ]),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(child: _bigToggle('全量 · 四步链式', _fullMode, () => setState(() => _fullMode = true), dark: true)),
          const SizedBox(width: 10),
          Expanded(child: _bigToggle('快速 · 跳过联网', !_fullMode, () => setState(() => _fullMode = false))),
        ]),
        const SizedBox(height: 10),
        Wrap(spacing: 8, runSpacing: 8, children: [
          _paramChip('并发 $_concurrency'), _paramChip('步超时 ${_stepTimeoutSec}s'),
          _paramChip('搜索词 $_keyword'), _paramChip('播放验证 ${_verifyPlay ? '开' : '关'}'),
          _paramChip('慢速阈值 ${_slowSec.toStringAsFixed(1)}s'), _paramChip('HTTP 探测 ${_httpProbe ? '开' : '关'}'),
        ]),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(child: OutlinedButton(onPressed: _running ? null : () => _loadSources(scanLocal: true), child: const Text('扫描'))),
          const SizedBox(width: 10),
          Expanded(flex: 2, child: FilledButton(
            style: FilledButton.styleFrom(backgroundColor: _red, padding: const EdgeInsets.symmetric(vertical: 14)),
            onPressed: _running ? () => setState(() => _cancel = true) : _start,
            child: Text(_running ? '停止检测 $_doneCount/$_totalTargets' : '立即检测'),
          )),
        ]),
        if (_running) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(value: _totalTargets == 0 ? null : _doneCount / _totalTargets, color: _red),
          Text('正在检测：$_current', style: const TextStyle(fontSize: 12, color: _muted)),
        ],
      ])),
      _statsRow(),
      _overview(),
      Padding(
        padding: const EdgeInsets.fromLTRB(14, 4, 14, 4),
        child: Row(children: [
          Expanded(child: TextField(
            decoration: const InputDecoration(hintText: '搜索结果（名称 / key / 类型）', prefixIcon: Icon(Icons.search), isDense: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(24)))),
            onChanged: (v) => setState(() => _query = v),
          )),
          const SizedBox(width: 8),
          FilledButton.tonal(
            style: FilledButton.styleFrom(foregroundColor: _red),
            onPressed: _running ? null : _purgeFailed,
            child: Text('删除失效 ${_countOf(DetectState.dead)}'),
          ),
        ]),
      ),
      for (var i = 0; i < rows.length; i++) _resultCard(i + 1, rows[i]),
      const SizedBox(height: 20),
    ]);
  }

  List<({String id, String name, String kind})> _visibleRows() {
    final q = _query.trim().toLowerCase();
    final rows = <({String id, String name, String kind})>[
      for (final e in _scopedEntries) (id: e.id, name: e.name, kind: e.kind.label),
      if (_includeLocal)
        for (final f in _localFiles) (id: f.id, name: stripTailRules(f.name, _tailRules), kind: '本地${f.ext}'),
    ];
    return rows.where((r) {
      if (_stateFilter != null && _results[r.id]?.state != _stateFilter) return false;
      if (_riskMode && _results[r.id]?.risk == null && _results.isNotEmpty) return false;
      return q.isEmpty || r.name.toLowerCase().contains(q) || r.kind.toLowerCase().contains(q);
    }).toList();
  }

  Widget _bigToggle(String label, bool active, VoidCallback onTap, {bool dark = false}) => InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 13),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? (dark ? _ink : _red) : const Color(0xFFF0F2F6),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Text(label, style: TextStyle(fontWeight: FontWeight.w700, color: active ? Colors.white : _muted)),
        ),
      );

  Widget _chip(String label, bool active, VoidCallback onTap) => InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(color: active ? _red : const Color(0xFFF0F2F6), borderRadius: BorderRadius.circular(20)),
          child: Text(label, style: TextStyle(color: active ? Colors.white : _ink, fontWeight: FontWeight.w600, fontSize: 13)),
        ),
      );

  Widget _paramChip(String label) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(color: const Color(0xFFF7F9FC), borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFFE3E9F2))),
        child: Text(label, style: const TextStyle(fontSize: 12, color: _ink)),
      );

  Widget _statsRow() {
    final done = _results.length;
    Widget stat(String v, String label, Color color, DetectState? filter) => Expanded(
          child: InkWell(
            onTap: () => setState(() => _stateFilter = _stateFilter == filter ? null : filter),
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 3),
              padding: const EdgeInsets.symmetric(vertical: 10),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14),
                  border: Border(top: BorderSide(color: color, width: 3))),
              child: Column(children: [
                Text(v, style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: color)),
                Text(label, style: const TextStyle(fontSize: 11, color: _muted)),
              ]),
            ),
          ),
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(11, 2, 11, 2),
      child: Row(children: [
        stat('$done', '全部', _red, null),
        stat('${_countOf(DetectState.ok)}', '可用', _green, DetectState.ok),
        stat('${_countOf(DetectState.part)}', '部分', _amber, DetectState.part),
        stat('${_countOf(DetectState.dead)}', '失效', _red, DetectState.dead),
        stat('${math.max(0, _totalTargets - done)}', '未测', _muted, null),
      ]),
    );
  }

  Widget _overview() {
    final done = math.max(1, _results.length);
    final ok = _countOf(DetectState.ok), part = _countOf(DetectState.part), dead = _countOf(DetectState.dead);
    Widget bar(String label, int n, Color color) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(children: [
            Container(width: 10, height: 10, decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(3))),
            const SizedBox(width: 8),
            SizedBox(width: 36, child: Text(label, style: const TextStyle(fontSize: 12, color: _ink))),
            Expanded(child: ClipRRect(borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(value: n / done, minHeight: 8, color: color, backgroundColor: const Color(0xFFE8EDF4)))),
            const SizedBox(width: 8),
            Text('$n · ${(n * 100 / done).round()}%', style: const TextStyle(fontSize: 12, color: _muted)),
          ]),
        );
    return _card(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Text('检测概览', style: TextStyle(fontWeight: FontWeight.w800, color: _ink, fontSize: 16)),
        const Spacer(),
        Text('共 $_totalTargets 个源', style: const TextStyle(color: _muted, fontSize: 12)),
      ]),
      const SizedBox(height: 10),
      Row(children: [
        SizedBox(width: 110, height: 110, child: CustomPaint(
          painter: _DonutPainter(ok / done, part / done, dead / done),
          child: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text('${(ok * 100 / done).round()}%', style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: _green)),
            const Text('可用率', style: TextStyle(fontSize: 11, color: _muted)),
          ])),
        )),
        const SizedBox(width: 16),
        Expanded(child: Column(children: [bar('可用', ok, _green), bar('部分', part, _amber), bar('失效', dead, _red)])),
      ]),
      if (_riskMode) Text('高危 $_highRisk 个', style: const TextStyle(color: _red, fontSize: 12)),
    ]));
  }

  Widget _resultCard(int index, ({String id, String name, String kind}) row) {
    final r = _results[row.id];
    final state = r?.state;
    final color = switch (state) {
      DetectState.ok => _green,
      DetectState.part => _amber,
      DetectState.dead => _red,
      _ => _muted,
    };
    final slow = r != null && r.ms > _slowSec * 1000;
    return Container(
      margin: const EdgeInsets.fromLTRB(14, 4, 14, 4),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16),
          border: Border(left: BorderSide(color: color, width: 4))),
      child: Row(children: [
        Icon(state == DetectState.ok ? Icons.check_circle : Icons.warning_amber, color: color, size: 22),
        const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Container(padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(border: Border.all(color: color), borderRadius: BorderRadius.circular(10)),
                child: Text('#$index', style: TextStyle(fontSize: 11, color: color, fontWeight: FontWeight.w700))),
            const SizedBox(width: 8),
            Expanded(child: Text(row.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.w700, color: color))),
            Text(row.kind, style: const TextStyle(fontSize: 11, color: _muted)),
          ]),
          const SizedBox(height: 5),
          Wrap(spacing: 6, children: [
            if (r != null) _paramChip('${r.passed}/${r.total}'),
            _paramChip(state?.label ?? '未测'),
            if (r != null) _paramChip(r.detail.length > 28 ? '${r.detail.substring(0, 28)}…' : r.detail),
            if (r?.risk != null) _paramChip('风险 ${r!.risk!.score} · ${r.risk!.bandLabel}'),
          ]),
          if (r != null) ...[
            const SizedBox(height: 6),
            ClipRRect(borderRadius: BorderRadius.circular(3),
                child: LinearProgressIndicator(value: r.total == 0 ? 0 : r.passed / r.total, minHeight: 5, color: color, backgroundColor: const Color(0xFFE8EDF4))),
          ],
        ])),
        Column(children: [
          if (r != null) Text(r.ms >= 1000 ? '${(r.ms / 1000).toStringAsFixed(1)}s' : '${r.ms}ms',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: slow ? _amber : _green)),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, size: 18, color: _muted),
            onSelected: (v) async {
              if (v == 'delete') await _deleteOne(row.id);
              if (v == 'skip') {
                setState(() => _skipped.add(row.id));
                await _savePrefs();
                _toast('已加入跳过清单');
              }
              if (v == 'detail' && r != null) _showDetail(r);
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'detail', child: Text('检测详情')),
              PopupMenuItem(value: 'skip', child: Text('跳过此源')),
              PopupMenuItem(value: 'delete', child: Text('删除此源')),
            ],
          ),
        ]),
      ]),
    );
  }

  void _showDetail(DetectOutcome r) {
    showModalBottomSheet<void>(
      context: context, isScrollControlled: true,
      builder: (c) => Padding(
        padding: const EdgeInsets.all(18),
        child: ListView(shrinkWrap: true, children: [
          Text(r.name, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: _ink)),
          Text('${r.kindLabel} · ${r.state.label} · ${r.passed}/${r.total} · ${r.ms}ms', style: const TextStyle(color: _muted)),
          const SizedBox(height: 10),
          Text(r.detail),
          for (final s in r.steps)
            ListTile(dense: true, leading: Icon(s.passed ? Icons.check_circle : Icons.cancel, color: s.passed ? _green : _red, size: 18),
                title: Text('${s.label}：${s.detail}', style: const TextStyle(fontSize: 13))),
          if (r.risk != null) Text('风险 ${r.risk!.score} · ${r.risk!.bandLabel}，命中 ${r.risk!.findings.length} 条'),
        ]),
      ),
    );
  }

  Widget _toolsBody() {
    Widget tool(String title, String sub, IconData icon, Color color, VoidCallback onTap) => Expanded(
          child: InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: onTap,
            child: Container(
              margin: const EdgeInsets.all(6), padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(18)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(icon, color: color, size: 28),
                const SizedBox(height: 10),
                Text(title, style: const TextStyle(fontWeight: FontWeight.w800, color: _ink, fontSize: 16)),
                Text(sub, style: const TextStyle(fontSize: 12, color: _muted)),
              ]),
            ),
          ),
        );
    return ListView(padding: const EdgeInsets.all(8), children: [
      Row(children: [
        tool('筛选源导出', '勾选打包 可用/部分/失效', Icons.download, _green, () => _export(riskOnly: false)),
        tool('风险源导出', '安全/警告/危险 打包', Icons.shield, Colors.blue, () => _export(riskOnly: true)),
      ]),
      Row(children: [
        tool('手动导入文件', 'py/json/js/php/html/m3u/txt', Icons.add, _red, _manualImport),
        tool('开始下一批', '清空结果重新检测', Icons.refresh, Colors.orange, () => setState(() { _results.clear(); _doneCount = 0; _tab = _Tab.detect; })),
      ]),
      Row(children: [
        tool('跳过清单', '${_skipped.length} 个已跳过 · 可恢复再扫', Icons.list, Colors.purple, _showSkipped),
        tool('运行日志', '共 ${_logs.length} 条 · 保留 24 小时', Icons.article, Colors.indigo, _showLogs),
      ]),
      Row(children: [
        tool('尾巴规则库', '发现新尾巴随时添加，导入时自动剥掉', Icons.label, Colors.amber.shade800, _editTailRules),
        const Expanded(child: SizedBox()),
      ]),
      _card(child: const Text('导入的源会进入源检测的「导入」范围，跑完四步检测后，可用源才能导出。本地目录源在「本地目录」范围，失效可直接删除文件。',
          style: TextStyle(color: _muted, fontSize: 13, height: 1.5))),
    ]);
  }

  void _showSkipped() => showModalBottomSheet<void>(
        context: context,
        builder: (c) => ListView(shrinkWrap: true, padding: const EdgeInsets.all(18), children: [
          const Text('跳过清单', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
          if (_skipped.isEmpty) const Padding(padding: EdgeInsets.all(16), child: Text('0 个已跳过')),
          for (final id in _skipped)
            ListTile(title: Text(id, style: const TextStyle(fontSize: 12)),
                trailing: TextButton(onPressed: () async {
                  setState(() => _skipped.remove(id));
                  await _savePrefs();
                  if (c.mounted) Navigator.pop(c);
                }, child: const Text('恢复'))),
        ]),
      );

  void _showLogs() => showModalBottomSheet<void>(
        context: context, isScrollControlled: true,
        builder: (c) => ListView(shrinkWrap: true, padding: const EdgeInsets.all(18), children: [
          const Text('运行日志', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
          for (final line in _logs) Padding(padding: const EdgeInsets.symmetric(vertical: 3), child: Text(line, style: const TextStyle(fontSize: 12))),
        ]),
      );

  Future<void> _editTailRules() async {
    final controller = TextEditingController(text: _tailRules.join('\n'));
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('尾巴规则库（一行一条）'),
        content: TextField(controller: controller, maxLines: 8),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('保存')),
        ],
      ),
    );
    if (ok == true) {
      setState(() => _tailRules = controller.text.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty).toList());
      await _savePrefs();
    }
  }

  Widget _settingsBody() {
    return ListView(children: [
      _card(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('检测设置', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: _ink)),
        const Text('扫描路径、检测模式与参数', style: TextStyle(color: _muted, fontSize: 12)),
        const SizedBox(height: 14),
        const Text('扫描路径', style: TextStyle(fontWeight: FontWeight.w700, color: _ink)),
        for (final root in _scanRoots)
          ListTile(dense: true, title: Text(root, style: const TextStyle(fontSize: 13)),
              trailing: TextButton(onPressed: () async {
                setState(() => _scanRoots = [for (final r in _scanRoots) if (r != root) r]);
                await _savePrefs();
                await _loadSources(scanLocal: true);
              }, child: const Text('取消'))),
        Row(children: [
          Expanded(child: FilledButton(onPressed: _addScanRoot, child: const Text('选择文件夹添加'))),
          const SizedBox(width: 10),
          Expanded(child: OutlinedButton(onPressed: () async {
            setState(() => _scanRoots = const ['/storage/emulated/0/MYTV']);
            await _savePrefs();
            await _loadSources(scanLocal: true);
          }, child: const Text('恢复默认'))),
        ]),
        const Text('子文件夹递归扫描；恢复默认扫 MYTV。删除本地源只删扫描目录内的源文件本身。',
            style: TextStyle(color: _muted, fontSize: 12, height: 1.5)),
      ])),
      _card(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('检测参数', style: TextStyle(fontWeight: FontWeight.w800, color: _ink, fontSize: 16)),
        _slider('并发数', _concurrency.toDouble(), 1, 32, (v) => setState(() => _concurrency = v.round()), '$_concurrency'),
        _slider('单步超时', _stepTimeoutSec.toDouble(), 3, 30, (v) => setState(() => _stepTimeoutSec = v.round()), '${_stepTimeoutSec}s'),
        _slider('慢速阈值', _slowSec, 1, 20, (v) => setState(() => _slowSec = v), '${_slowSec.toStringAsFixed(1)}s'),
        TextFormField(
          initialValue: _keyword,
          decoration: const InputDecoration(labelText: '搜索验证词'),
          onChanged: (v) => _keyword = v,
        ),
        SwitchListTile(title: const Text('播放验证'), subtitle: const Text('第 4 步：解析首集播放地址取流'),
            value: _verifyPlay, onChanged: (v) => setState(() => _verifyPlay = v)),
        SwitchListTile(title: const Text('HTTP 联网探测'), subtitle: const Text('本地源域名探测'),
            value: _httpProbe, onChanged: (v) => setState(() => _httpProbe = v)),
        const SizedBox(height: 8),
        SizedBox(width: double.infinity, child: FilledButton(
          style: FilledButton.styleFrom(backgroundColor: _red, padding: const EdgeInsets.symmetric(vertical: 14)),
          onPressed: () async {
            await _savePrefs();
            _toast('已保存，下一次检测按新参数跑');
          },
          child: const Text('保存'),
        )),
      ])),
    ]);
  }

  Widget _slider(String label, double value, double min, double max, ValueChanged<double> onChanged, String shown) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [Text(label, style: const TextStyle(fontWeight: FontWeight.w700, color: _ink)), const Spacer(),
            Chip(label: Text(shown), visualDensity: VisualDensity.compact)]),
          Slider(value: value.clamp(min, max), min: min, max: max, onChanged: onChanged),
        ],
      );

  Future<void> _addScanRoot() async {
    final controller = TextEditingController(text: '/storage/emulated/0/MYTV');
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('添加扫描文件夹'),
        content: TextField(controller: controller, decoration: const InputDecoration(hintText: '/storage/emulated/0/MYTV')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('添加')),
        ],
      ),
    );
    if (ok == true && controller.text.trim().isNotEmpty) {
      setState(() => _scanRoots = {..._scanRoots, controller.text.trim()}.toList());
      await _savePrefs();
      await _loadSources(scanLocal: true);
    }
  }

  Widget _bottomNav() => Container(
        margin: const EdgeInsets.fromLTRB(14, 4, 14, 10),
        padding: const EdgeInsets.all(6),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(24),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.08), blurRadius: 16)]),
        child: Row(children: [
          _navItem(_Tab.detect, Icons.search, '源检测'),
          _navItem(_Tab.tools, Icons.build, '工具'),
          _navItem(_Tab.settings, Icons.settings, '设置'),
        ]),
      );

  Widget _navItem(_Tab tab, IconData icon, String label) => Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: () => setState(() => _tab = tab),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 9),
            decoration: BoxDecoration(color: _tab == tab ? _red : Colors.transparent, borderRadius: BorderRadius.circular(18)),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, color: _tab == tab ? Colors.white : _muted, size: 21),
              Text(label, style: TextStyle(fontSize: 12, color: _tab == tab ? Colors.white : _muted, fontWeight: FontWeight.w700)),
            ]),
          ),
        ),
      );
}

class _DonutPainter extends CustomPainter {
  _DonutPainter(this.ok, this.part, this.dead);
  final double ok, part, dead;
  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final paint = Paint()..style = PaintingStyle.stroke..strokeWidth = 16;
    paint.color = const Color(0xFFE8EDF4);
    canvas.drawArc(rect.deflate(9), 0, math.pi * 2, false, paint);
    var start = -math.pi / 2;
    for (final (frac, color) in [(ok, _green), (part, _amber), (dead, _red)]) {
      if (frac <= 0) continue;
      paint.color = color;
      canvas.drawArc(rect.deflate(9), start, frac * math.pi * 2, false, paint);
      start += frac * math.pi * 2;
    }
  }

  @override
  bool shouldRepaint(_DonutPainter old) => ok != old.ok || part != old.part || dead != old.dead;
}
