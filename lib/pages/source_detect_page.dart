import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../services/public_folder.dart';
import '../services/site_recycle_bin.dart';
import '../services/source_detect.dart';
import '../services/source_purge.dart';
import '../services/source_registry.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';

/// 源检测页：对**站源管理里已登记的源**跑取流全链（取流成功才算成功）+ 101 条风险规则。
///
/// 与原「源检测」工具的分工不同：那边扫手机里所有 py 文件，这边只测
/// 本站真正在用的源（内置 / 插件 / 导入 / 书源），结果直接对应到用户
/// 能看见的站，测完就能决定留哪个、删哪个。
class SourceDetectPage extends StatefulWidget {
  const SourceDetectPage({super.key});

  @override
  State<SourceDetectPage> createState() => _SourceDetectPageState();
}

enum _Mode { valid, risk, all }

class _SourceDetectPageState extends State<SourceDetectPage> {
  List<SourceEntry> _entries = const [];
  final Map<String, DetectOutcome> _results = {};
  bool _loading = true;
  bool _running = false;
  bool _deep = true;
  bool _withRisk = true;
  bool _verifyPlay = true;
  String _keyword = '';
  _Mode _mode = _Mode.valid;
  DetectState? _stateFilter;
  String? _levelFilter;
  int _cursor = 0;
  String _current = '';
  bool _cancel = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadSources());
  }

  Future<void> _loadSources() async {
    try {
      await SourceRegistry.instance.load();
      await SiteRecycleBin.instance.load();
    } catch (_) {}
    // 已卸载进回收站的站不再列（判死卸载后本页同步消失，
    // 不留「删了还在」的假象；恢复后回来重进本页即重现）。
    final recycled = SiteRecycleBin.instance.ids;
    final list = <SourceEntry>[
      for (final entry in SourceRegistry.instance.custom)
        if (!recycled.contains(entry.id)) entry,
    ];
    list.sort((a, b) => a.name.compareTo(b.name));
    if (!mounted) return;
    setState(() {
      _entries = list;
      _loading = false;
    });
  }

  int get _done => _results.length;

  int _countOf(DetectState state) =>
      _results.values.where((r) => r.state == state).length;

  int get _highRisk =>
      _results.values.where((r) => r.risk?.band == DetectLevel.high).length;

  Future<void> _start() async {
    if (_running || _entries.isEmpty) return;
    setState(() {
      _running = true;
      _cancel = false;
      _cursor = 0;
      _current = '';
      _results.clear();
    });
    for (var i = 0; i < _entries.length; i++) {
      if (_cancel) break;
      final entry = _entries[i];
      if (!mounted) return;
      setState(() {
        _cursor = i + 1;
        _current = entry.name;
      });
      DetectOutcome outcome;
      try {
        outcome = await SourceDetectService.detect(
          entry,
          deep: _deep,
          withRisk: _withRisk,
          verifyPlay: _verifyPlay,
          keyword: _keyword.trim().isEmpty ? '爱' : _keyword.trim(),
        );
      } catch (error) {
        outcome = DetectOutcome(
          siteId: entry.id,
          name: entry.name,
          kindLabel: entry.kind.label,
          state: DetectState.none,
          passed: 0,
          total: 0,
          detail: '检测异常：$error',
          ms: 0,
          steps: const [],
        );
      }
      if (!mounted) return;
      setState(() => _results[entry.id] = outcome);
    }
    if (!mounted) return;
    setState(() {
      _running = false;
      _current = '';
    });
  }

  void _stop() {
    setState(() => _cancel = true);
  }

  /// 判死自动卸载（2026-12-18 用户令）：多轮复核取流全链失败
  /// 才判死，内置卸载记墓碑、导入 py 删源文件、插件卸本体，
  /// 完事弹清单报告。已跑过普通检测且有失败站时只复核失败站
  /// （按钮显「卸载失败 N」），没结果时全量判死。
  Future<void> _startPurge() async {
    if (_running || _entries.isEmpty) return;
    final deadIds = {
      for (final result in _results.values)
        if (result.state == DetectState.dead) result.siteId,
    };
    final targets = deadIds.isEmpty
        ? _entries
        : [
            for (final entry in _entries)
              if (deadIds.contains(entry.id)) entry,
          ];
    if (targets.isEmpty) return;
    setState(() {
      _running = true;
      _cancel = false;
      _cursor = 0;
      _current = '';
    });
    final report = await SourcePurgeService.run(
      targets,
      isCancelled: () => _cancel,
      onProgress: (done, total, name) {
        if (!mounted) return;
        setState(() {
          _cursor = done;
          _current = name;
        });
      },
    );
    if (!mounted) return;
    setState(() {
      _running = false;
      _current = '';
      // 已卸载站的结果摘掉，失效计数随之归零、不重复卸载。
      for (final site in report.deleted) {
        _results.remove(site.entry.id);
      }
    });
    await _loadSources();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('source-purge-report-dialog'),
        title: const Text('判死自动卸载报告'),
        content: SingleChildScrollView(
          child: Text(report.summaryText, style: const TextStyle(fontSize: 13)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  List<SourceEntry> get _visible {
    final query = _keyword.trim().toLowerCase();
    return _entries.where((entry) {
      final result = _results[entry.id];
      if (_mode == _Mode.valid) {
        if (_stateFilter != null && result?.state != _stateFilter) return false;
      } else if (_mode == _Mode.risk) {
        if (_levelFilter != null && result?.risk?.band != _levelFilter) {
          return false;
        }
      }
      if (query.isEmpty) return true;
      return entry.name.toLowerCase().contains(query) ||
          entry.kind.label.toLowerCase().contains(query);
    }).toList();
  }

  Future<void> _export() async {
    if (_results.isEmpty) {
      _toast('还没有结果可导出，先跑一次检测');
      return;
    }
    try {
      final root = await PublicFolder.publicRoot();
      final dir = Directory('$root/源检测');
      if (!await dir.exists()) await dir.create(recursive: true);
      final stamp = _stampNow();
      final file = File('${dir.path}/源检测_$stamp.json');
      final rows = [
        for (final entry in _entries)
          if (_results[entry.id] != null) _results[entry.id]!.toJson(),
      ];
      final payload = {
        'version': DetectRules.version,
        'generatedAt': stamp,
        'total': rows.length,
        'ok': _countOf(DetectState.ok),
        'part': _countOf(DetectState.part),
        'dead': _countOf(DetectState.dead),
        'highRisk': _highRisk,
        'results': rows,
      };
      await file.writeAsString(
        const JsonEncoder.withIndent('  ').convert(payload),
      );
      _toast('已导出到 源检测/$stamp.json');
    } catch (error) {
      _toast('导出失败：$error');
    }
  }

  String _stampNow() {
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${now.year}${two(now.month)}${two(now.day)}_'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}';
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        title: const Text('源检测'),
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            tooltip: '导出结果',
            onPressed: _export,
            icon: const Icon(Icons.ios_share_outlined),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                _header(),
                _filters(),
                Divider(height: 1, color: moyiDarkCardBorder),
                Expanded(child: _list()),
                _footer(),
              ],
            ),
    );
  }

  Widget _header() {
    final total = _entries.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _stat('共', '$total', moyiBodyOnDark),
              _stat(
                '取流成功',
                '${_countOf(DetectState.ok)}',
                const Color(0xFF4CAF7D),
              ),
              _stat(
                '未算成功',
                '${_countOf(DetectState.part)}',
                const Color(0xFFD8A33A),
              ),
              _stat(
                '检测失败',
                '${_countOf(DetectState.dead)}',
                const Color(0xFFD9534F),
              ),
              _stat('高危', '$_highRisk', const Color(0xFFE0556A)),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            _running
                ? '正在检测 $_cursor/$total · $_current'
                : (_done == 0
                      ? '对站源管理里已登记的源做结构与真跑检测，另附风险评分'
                      : '已测 $_done/$total · 规则库 v${DetectRules.version}'),
            style: TextStyle(
              color: _running ? moyiGold : moyiMutedOnDark,
              fontSize: 12,
            ),
          ),
          if (_running) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: _entries.isEmpty ? null : _cursor / _entries.length,
                minHeight: 4,
                backgroundColor: moyiDarkCardBorder,
                valueColor: AlwaysStoppedAnimation<Color>(moyiGold),
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              _option('搜索取样', _deep, (v) => setState(() => _deep = v)),
              _option('风险扫描', _withRisk, (v) => setState(() => _withRisk = v)),
              _option(
                '验播放（取流成功才算成功）',
                _verifyPlay,
                (v) => setState(() => _verifyPlay = v),
                enabled: true,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _option(
    String label,
    bool value,
    ValueChanged<bool> onChanged, {
    bool enabled = true,
  }) {
    final active = value && enabled;
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: enabled ? () => onChanged(!value) : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: active ? moyiGold.withValues(alpha: 0.16) : Colors.transparent,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: active ? moyiGold : moyiDarkCardBorder),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: !enabled
                ? moyiMutedOnDark.withValues(alpha: 0.4)
                : (active ? moyiGold : moyiMutedOnDark),
            fontSize: 12,
          ),
        ),
      ),
    );
  }

  Widget _stat(String label, String value, Color color) => Expanded(
    child: Column(
      children: [
        Text(
          value,
          style: TextStyle(
            color: color,
            fontSize: 18,
            fontWeight: FontWeight.w600,
          ),
        ),
        Text(label, style: TextStyle(color: moyiMutedOnDark, fontSize: 11)),
      ],
    ),
  );

  Widget _filters() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  style: TextStyle(color: moyiBodyOnDark, fontSize: 13),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '搜站名 / 类型 / 关键词',
                    hintStyle: TextStyle(color: moyiMutedOnDark, fontSize: 13),
                    prefixIcon: Icon(
                      Icons.search,
                      size: 18,
                      color: moyiMutedOnDark,
                    ),
                  ),
                  onChanged: (value) => setState(() => _keyword = value),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              _modeChip('有效性', _Mode.valid),
              const SizedBox(width: 6),
              _modeChip('风险', _Mode.risk),
              const SizedBox(width: 6),
              _modeChip('全部', _Mode.all),
              const Spacer(),
              if (_mode == _Mode.valid) _stateDropdown(),
              if (_mode == _Mode.risk) _levelDropdown(),
            ],
          ),
        ],
      ),
    );
  }

  Widget _modeChip(String label, _Mode mode) {
    final active = _mode == mode;
    return GestureDetector(
      onTap: () => setState(() => _mode = mode),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: active ? moyiGold.withValues(alpha: 0.18) : Colors.transparent,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: active ? moyiGold : moyiDarkCardBorder),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? moyiGold : moyiMutedOnDark,
            fontSize: 12,
          ),
        ),
      ),
    );
  }

  Widget _stateDropdown() => DropdownButtonHideUnderline(
    child: DropdownButton<DetectState?>(
      value: _stateFilter,
      hint: Text('状态', style: TextStyle(color: moyiMutedOnDark, fontSize: 12)),
      dropdownColor: const Color(0xFF1B1A20),
      style: TextStyle(color: moyiBodyOnDark, fontSize: 12),
      items: [
        const DropdownMenuItem<DetectState?>(value: null, child: Text('全部状态')),
        for (final state in DetectState.values)
          DropdownMenuItem<DetectState?>(
            value: state,
            child: Text(state.label),
          ),
      ],
      onChanged: (value) => setState(() => _stateFilter = value),
    ),
  );

  Widget _levelDropdown() => DropdownButtonHideUnderline(
    child: DropdownButton<String?>(
      value: _levelFilter,
      hint: Text('等级', style: TextStyle(color: moyiMutedOnDark, fontSize: 12)),
      dropdownColor: const Color(0xFF1B1A20),
      style: TextStyle(color: moyiBodyOnDark, fontSize: 12),
      items: [
        const DropdownMenuItem<String?>(value: null, child: Text('全部等级')),
        for (final level in [
          DetectLevel.high,
          DetectLevel.mid,
          DetectLevel.low,
        ])
          DropdownMenuItem<String?>(
            value: level,
            child: Text(DetectLevel.label(level)),
          ),
      ],
      onChanged: (value) => setState(() => _levelFilter = value),
    ),
  );

  Widget _list() {
    final rows = _visible;
    if (rows.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            _entries.isEmpty ? '站源管理里还没有可检测的源。先导入站点，再回来测。' : '没有符合筛选的源',
            textAlign: TextAlign.center,
            style: TextStyle(color: moyiMutedOnDark, fontSize: 13),
          ),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      itemCount: rows.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, index) => _row(rows[index]),
    );
  }

  Widget _row(SourceEntry entry) {
    final result = _results[entry.id];
    final isCurrent = _running && _current == entry.name;
    return Material(
      color: const Color(0xFF17161C),
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: result == null ? null : () => _showDetail(result),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              _stateBadge(result, isCurrent),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            entry.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: moyiBodyOnDark,
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          entry.kind.label,
                          style: TextStyle(
                            color: moyiMutedOnDark,
                            fontSize: 10,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      result?.detail ?? '未检测',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: moyiMutedOnDark, fontSize: 11),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (result != null)
                    Text(
                      '${result.ms}ms',
                      style: TextStyle(color: moyiMutedOnDark, fontSize: 10),
                    ),
                  if (result?.risk != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      '${result!.risk!.score} · ${result.risk!.bandLabel}',
                      style: TextStyle(
                        color: _levelColor(result.risk!.band),
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Color _levelColor(String level) => switch (level) {
    DetectLevel.high => const Color(0xFFE0556A),
    DetectLevel.mid => const Color(0xFFD8A33A),
    _ => const Color(0xFF4CAF7D),
  };

  Widget _stateBadge(DetectOutcome? result, bool current) {
    if (current) {
      return SizedBox(
        width: 40,
        child: Center(
          child: SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              valueColor: AlwaysStoppedAnimation<Color>(moyiGold),
            ),
          ),
        ),
      );
    }
    final state = result?.state;
    final color = switch (state) {
      DetectState.ok => const Color(0xFF4CAF7D),
      DetectState.part => const Color(0xFFD8A33A),
      DetectState.dead => const Color(0xFFD9534F),
      DetectState.none => moyiMutedOnDark,
      null => moyiMutedOnDark,
    };
    return SizedBox(
      width: 40,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 3),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          state?.label ?? '待测',
          textAlign: TextAlign.center,
          style: TextStyle(color: color, fontSize: 10),
        ),
      ),
    );
  }

  void _showDetail(DetectOutcome result) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: moyiSheetFillNow,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (context) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.62,
        maxChildSize: 0.92,
        builder: (context, controller) => ListView(
          controller: controller,
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 28),
          children: [
            Text(
              result.name,
              style: TextStyle(
                color: moyiBodyOnDark,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '${result.kindLabel} · ${result.state.label} · '
              '${result.passed}/${result.total} 通过 · ${result.ms}ms',
              style: TextStyle(color: moyiMutedOnDark, fontSize: 12),
            ),
            const SizedBox(height: 14),
            Text(
              '检测步骤',
              style: TextStyle(
                color: moyiBodyOnDark,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            for (final step in result.steps)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      step.passed
                          ? Icons.check_circle_outline
                          : Icons.remove_circle_outline,
                      size: 15,
                      color: step.passed
                          ? const Color(0xFF4CAF7D)
                          : const Color(0xFFD9534F),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '${step.label}：${step.detail}'
                        '${step.counted ? '' : '（不计数）'} · ${step.ms}ms',
                        style: TextStyle(
                          color: moyiMutedOnDark,
                          fontSize: 12,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (result.risk != null) ...[
              const SizedBox(height: 16),
              Row(
                children: [
                  Text(
                    '风险扫描',
                    style: TextStyle(
                      color: moyiBodyOnDark,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${result.risk!.score} 分 · ${result.risk!.bandLabel}',
                    style: TextStyle(
                      color: _levelColor(result.risk!.band),
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              if (result.risk!.findings.isEmpty)
                Text(
                  '没有命中任何规则',
                  style: TextStyle(color: moyiMutedOnDark, fontSize: 12),
                )
              else
                for (final finding in result.risk!.findings)
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1B1A20),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              finding.id,
                              style: TextStyle(
                                color: _levelColor(finding.level),
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                '${finding.name} · 第 ${finding.line} 行 · '
                                '+${finding.score}',
                                style: TextStyle(
                                  color: moyiBodyOnDark,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (finding.snippet.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            finding.snippet,
                            style: TextStyle(
                              color: moyiMutedOnDark,
                              fontSize: 10,
                              fontFamily: 'monospace',
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _footer() {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
        child: Row(
          children: [
            Expanded(
              child: Text(
                _running
                    ? '点右上角停止可中断，已测结果保留'
                    : (_visible.length == _entries.length
                          ? '共 ${_entries.length} 个源'
                          : '筛选出 ${_visible.length} 个'),
                style: TextStyle(color: moyiMutedOnDark, fontSize: 11),
              ),
            ),
            const SizedBox(width: 10),
            if (_running)
              OutlinedButton(
                onPressed: _stop,
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFFD9534F),
                  side: const BorderSide(color: Color(0xFFD9534F)),
                ),
                child: const Text('停止'),
              )
            else ...[
              OutlinedButton(
                key: const ValueKey('source-detect-purge'),
                onPressed: _entries.isEmpty ? null : _startPurge,
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFFD9534F),
                  side: const BorderSide(color: Color(0xFFD9534F)),
                ),
                child: Text(
                  _countOf(DetectState.dead) > 0
                      ? '卸载失败 ${_countOf(DetectState.dead)}'
                      : '判死自动卸载',
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _entries.isEmpty ? null : _start,
                style: FilledButton.styleFrom(
                  backgroundColor: moyiGold,
                  foregroundColor: const Color(0xFF1A1408),
                ),
                child: Text(_done == 0 ? '开始检测' : '重新检测'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
