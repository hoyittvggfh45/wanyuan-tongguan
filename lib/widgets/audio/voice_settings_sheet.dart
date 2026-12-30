import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../home/home_design.dart';
import '../home/home_sheet.dart';

/// One selectable entry in the 声音设置 sheet.
class VoiceOption {
  const VoiceOption({
    required this.id,
    required this.title,
    this.description = '',
    this.badge = '',
    this.isMultiTone = false,
  });

  final String id;
  final String title;
  final String description;
  final String badge;
  final bool isMultiTone;
}

/// 离线声音包一行（多说话人模型包/场景音效包）的下载状态。
class OfflinePackOption {
  const OfflinePackOption({
    required this.id,
    required this.title,
    required this.description,
    required this.sizeLabel,
    required this.downloaded,
    this.resumeLabel = '',
  });

  final String id;
  final String title;
  final String description;
  final String sizeLabel;
  final bool downloaded;

  /// 断点已下比例明示（如「已下 37%」），非空时按钮是继续下载。
  final String resumeLabel;
}

/// 小说听书的音色定制（多人朗读/男声女声/语速/音调/试听/
/// 场景音效/离线声音包）。只有其他书源小说听书页传，番茄
/// 智能朗读不传、面板保持原样。
class VoiceCustomization {
  const VoiceCustomization({
    required this.multiVoice,
    required this.maleId,
    required this.femaleId,
    required this.rateFactor,
    required this.pitchPercent,
    required this.onChanged,
    required this.onPreview,
    this.sceneEnabled = true,
    this.sceneIntensity = 0.35,
    this.sceneManualId,
    this.onSceneChanged,
    this.sceneCurrentLabel,
    this.offlinePacks = const [],
    this.onDownloadPack,
    this.onDeletePack,
    this.voicePackProgress,
    this.routeLabel,
  });

  final bool multiVoice;
  final String maleId;
  final String femaleId;
  final double rateFactor;
  final int pitchPercent;
  final Future<void> Function({
    bool? multiVoice,
    String? maleId,
    String? femaleId,
    double? rateFactor,
    int? pitchPercent,
  })
  onChanged;
  final Future<void> Function(String voiceId) onPreview;

  /// 场景音效（战场枪炮/雨夜等）：开关、强度、手动场景
  /// （null=按正文自动判定）。改动即时生效不重载章节。
  final bool sceneEnabled;
  final double sceneIntensity;
  final String? sceneManualId;
  final Future<void> Function({
    bool? enabled,
    double? intensity,
    String? manualId,
    bool clearManual,
  })?
  onSceneChanged;

  /// 离线声音包下载管理：大小/进度/已下载/删除。
  final List<OfflinePackOption> offlinePacks;
  final Future<void> Function(
    String packId,
    void Function(double progress) onProgress,
  )?
  onDownloadPack;
  final Future<void> Function(String packId)? onDeletePack;

  /// 当前场景明示（逐句跟随实时变）：战场枪炮·枪声/安静/手动锁定。
  final ValueListenable<String>? sceneCurrentLabel;

  /// 离线语音包下载进度静态通知：关设置切界面下载继续，
  /// 重开设置凭它重新挂上进度，不归零。
  final ValueListenable<double?>? voicePackProgress;

  /// 当前实际合成路线与音色明示（在线 Edge·云希 / 离线 Kokoro·
  /// 云希 / 百度备用单女声），选了什么、实际播的什么一眼对上。
  final ValueListenable<String>? routeLabel;
}

/// 声音设置 panel mirroring the official client: 真人讲书 rows, then a
/// two-column 智能朗读 grid.
///
/// The official panel also has an 离线朗读 grid with download affordances.
/// It was never rendered here (the download affordance is a stub telling the
/// user to download in the official client), so the unreachable offline
/// parameter chain was removed rather than half-kept; playinfo rejects
/// offline tone ids outright and the selection filter still excludes them.
class VoiceSettingsSheet extends StatefulWidget {
  final String selectedId;
  final List<VoiceOption> narrators;
  final List<VoiceOption> online;
  final ValueChanged<VoiceOption> onSelect;

  /// 顶部的灰色说明，只在特定入口（阅读页胶囊）传；听书页不传。
  final String? notice;
  final VoiceCustomization? customization;

  const VoiceSettingsSheet({
    super.key,
    required this.selectedId,
    this.narrators = const [],
    this.online = const [],
    required this.onSelect,
    this.notice,
    this.customization,
  });

  @override
  State<VoiceSettingsSheet> createState() => _VoiceSettingsSheetState();
}

class _VoiceSettingsSheetState extends State<VoiceSettingsSheet> {
  /// 当前在给哪个角色选音色：narration 旁白 / male 男声 / female 女声。
  String _role = 'narration';
  late bool _multiVoice = widget.customization?.multiVoice ?? false;
  late String _maleId = widget.customization?.maleId ?? '';
  late String _femaleId = widget.customization?.femaleId ?? '';
  late double _rateFactor = widget.customization?.rateFactor ?? 1;
  late int _pitchPercent = widget.customization?.pitchPercent ?? 0;
  late bool _sceneEnabled = widget.customization?.sceneEnabled ?? true;
  late double _sceneIntensity = widget.customization?.sceneIntensity ?? 0.55;
  late String? _sceneManualId = widget.customization?.sceneManualId;
  late List<OfflinePackOption> _packs = [
    ...?widget.customization?.offlinePacks,
  ];
  final Map<String, double> _packProgress = {};
  String? _previewingId;
  String _sceneCurrent = '';
  String _routeLabel = '';

  @override
  void initState() {
    super.initState();
    final customization = widget.customization;
    _sceneCurrent = customization?.sceneCurrentLabel?.value ?? '';
    customization?.sceneCurrentLabel?.addListener(_onSceneCurrent);
    _routeLabel = customization?.routeLabel?.value ?? '';
    customization?.routeLabel?.addListener(_onRouteLabel);
    customization?.voicePackProgress?.addListener(_onPackProgress);
    final progress = customization?.voicePackProgress?.value;
    if (progress != null && progress < 1) {
      _packProgress['voice'] = progress;
    }
  }

  @override
  void dispose() {
    widget.customization?.sceneCurrentLabel?.removeListener(_onSceneCurrent);
    widget.customization?.routeLabel?.removeListener(_onRouteLabel);
    widget.customization?.voicePackProgress?.removeListener(_onPackProgress);
    super.dispose();
  }

  void _onSceneCurrent() {
    if (!mounted) return;
    setState(
      () =>
          _sceneCurrent = widget.customization?.sceneCurrentLabel?.value ?? '',
    );
  }

  void _onRouteLabel() {
    if (!mounted) return;
    setState(() => _routeLabel = widget.customization?.routeLabel?.value ?? '');
  }

  void _onPackProgress() {
    if (!mounted) return;
    final progress = widget.customization?.voicePackProgress?.value;
    if (progress == null) return;
    setState(() {
      if (progress >= 1) {
        _packProgress.remove('voice');
        _packs = [
          for (final p in _packs)
            if (p.id == 'voice')
              OfflinePackOption(
                id: p.id,
                title: p.title,
                description: p.description,
                sizeLabel: p.sizeLabel,
                downloaded: true,
              )
            else
              p,
        ];
      } else {
        _packProgress['voice'] = progress;
      }
    });
  }

  String get _selectedForRole => switch (_role) {
    'male' => _maleId,
    'female' => _femaleId,
    _ => widget.selectedId,
  };

  void _selectVoice(VoiceOption voice) {
    final customization = widget.customization;
    if (customization == null || _role == 'narration') {
      widget.onSelect(voice);
      return;
    }
    setState(() {
      if (_role == 'male') {
        _maleId = voice.id;
      } else {
        _femaleId = voice.id;
      }
    });
    customization.onChanged(
      maleId: _role == 'male' ? voice.id : null,
      femaleId: _role == 'female' ? voice.id : null,
    );
  }

  Future<void> _preview(VoiceOption voice) async {
    final customization = widget.customization;
    if (customization == null || _previewingId != null) return;
    setState(() => _previewingId = voice.id);
    try {
      await customization.onPreview(voice.id);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('试听失败，请检查网络后重试')));
      }
    } finally {
      if (mounted) setState(() => _previewingId = null);
    }
  }

  List<Widget> _customizationSection(BuildContext context) {
    final palette = HomePalette.of(context);
    final customization = widget.customization!;
    Widget roleChip(String role, String label) {
      final selected = _role == role;
      return Expanded(
        child: HomePressable(
          key: ValueKey('voice_role_$role'),
          semanticLabel: label,
          onTap: () => setState(() => _role = role),
          borderRadius: BorderRadius.circular(8),
          child: Container(
            height: 36,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected
                  ? HomePalette.accent.withValues(alpha: 0.16)
                  : palette.soft,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: selected
                    ? HomePalette.accent.withValues(alpha: 0.55)
                    : Colors.transparent,
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                color: selected ? palette.accentText : palette.ink,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      );
    }

    return [
      if (_routeLabel.isNotEmpty) ...[
        Text(
          '当前实际：$_routeLabel',
          key: const Key('voice_route_current'),
          style: TextStyle(color: palette.accentText, fontSize: 12),
        ),
        const SizedBox(height: 8),
      ],
      Row(
        children: [
          const Expanded(child: _SectionTitle('多人朗读')),
          Switch(
            key: const Key('voice_multi_switch'),
            value: _multiVoice,
            onChanged: (value) {
              setState(() => _multiVoice = value);
              customization.onChanged(multiVoice: value);
            },
          ),
        ],
      ),
      Text(
        '旁白、男声、女声分角色朗读，对话自动分男女声',
        style: TextStyle(color: palette.muted, fontSize: 12),
      ),
      const SizedBox(height: 12),
      Row(
        children: [
          roleChip('narration', '旁白'),
          const SizedBox(width: 8),
          roleChip('male', '男声'),
          const SizedBox(width: 8),
          roleChip('female', '女声'),
        ],
      ),
      const SizedBox(height: 16),
      Row(
        children: [
          Text('语速', style: TextStyle(color: palette.ink, fontSize: 13)),
          Expanded(
            child: Slider(
              key: const Key('voice_rate_slider'),
              value: _rateFactor,
              min: 0.7,
              max: 1.4,
              divisions: 14,
              onChanged: (value) => setState(() => _rateFactor = value),
              onChangeEnd: (value) =>
                  customization.onChanged(rateFactor: value),
            ),
          ),
          Text(
            '${_rateFactor.toStringAsFixed(2)}×',
            style: TextStyle(color: palette.muted, fontSize: 12),
          ),
        ],
      ),
      Row(
        children: [
          Text('音调', style: TextStyle(color: palette.ink, fontSize: 13)),
          Expanded(
            child: Slider(
              key: const Key('voice_pitch_slider'),
              value: _pitchPercent.toDouble(),
              min: -30,
              max: 30,
              divisions: 12,
              onChanged: (value) =>
                  setState(() => _pitchPercent = value.round()),
              onChangeEnd: (value) =>
                  customization.onChanged(pitchPercent: value.round()),
            ),
          ),
          Text(
            _pitchPercent > 0 ? '+$_pitchPercent' : '$_pitchPercent',
            style: TextStyle(color: palette.muted, fontSize: 12),
          ),
        ],
      ),
      const SizedBox(height: 8),
    ];
  }

  static const _sceneChoices = <(String?, String)>[
    (null, '自动'),
    ('battlefield', '战场枪炮'),
    ('rain', '雨夜'),
    ('wind', '风雪'),
    ('forest', '山林'),
    ('city', '城市'),
    ('sea', '海边'),
    ('indoor', '室内'),
  ];

  List<Widget> _sceneSection(BuildContext context) {
    final palette = HomePalette.of(context);
    final customization = widget.customization!;
    if (customization.onSceneChanged == null) return const [];
    return [
      Row(
        children: [
          const Expanded(child: _SectionTitle('场景音效')),
          Switch(
            key: const Key('voice_scene_switch'),
            value: _sceneEnabled,
            onChanged: (value) {
              setState(() => _sceneEnabled = value);
              customization.onSceneChanged!(enabled: value);
            },
          ),
        ],
      ),
      Text(
        '逐句跟随小说文字配环境声：播到枪炮句响枪炮、雨夜句下雨、无线索渐弱到安静；手动选一类则锁定',
        style: TextStyle(color: palette.muted, fontSize: 12),
      ),
      if (_sceneCurrent.isNotEmpty) ...[
        const SizedBox(height: 4),
        Text(
          '当前场景：$_sceneCurrent',
          key: const Key('voice_scene_current'),
          style: TextStyle(color: palette.accentText, fontSize: 12),
        ),
      ],
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final (id, label) in _sceneChoices)
            ChoiceChip(
              key: ValueKey('voice_scene_${id ?? 'auto'}'),
              label: Text(label),
              selected: _sceneManualId == id,
              onSelected: (_) {
                setState(() => _sceneManualId = id);
                customization.onSceneChanged!(
                  manualId: id,
                  clearManual: id == null,
                );
              },
            ),
        ],
      ),
      Row(
        children: [
          Text('强度', style: TextStyle(color: palette.ink, fontSize: 13)),
          Expanded(
            child: Slider(
              key: const Key('voice_scene_intensity'),
              value: _sceneIntensity,
              min: 0,
              max: 1,
              divisions: 10,
              onChanged: (value) => setState(() => _sceneIntensity = value),
              onChangeEnd: (value) =>
                  customization.onSceneChanged!(intensity: value),
            ),
          ),
          Text(
            '${(_sceneIntensity * 100).round()}%',
            style: TextStyle(color: palette.muted, fontSize: 12),
          ),
        ],
      ),
      const SizedBox(height: 8),
    ];
  }

  List<Widget> _offlinePackSection(BuildContext context) {
    final palette = HomePalette.of(context);
    final customization = widget.customization!;
    if (_packs.isEmpty || customization.onDownloadPack == null) {
      return const [];
    }
    return [
      const _SectionTitle('离线声音包'),
      const SizedBox(height: 4),
      Text(
        '下载到手机后断网也能听，男女多声与场景声都在本机合成',
        style: TextStyle(color: palette.muted, fontSize: 12),
      ),
      const SizedBox(height: 12),
      for (final pack in _packs) ...[
        Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(
            color: palette.soft,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      pack.title,
                      style: TextStyle(
                        color: palette.ink,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    pack.downloaded
                        ? '已下载'
                        : (pack.resumeLabel.isEmpty
                              ? pack.sizeLabel
                              : '${pack.resumeLabel} · ${pack.sizeLabel}'),
                    style: TextStyle(
                      color: pack.downloaded
                          ? palette.accentText
                          : palette.muted,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                pack.description,
                style: TextStyle(color: palette.muted, fontSize: 12),
              ),
              if (_packProgress[pack.id] != null) ...[
                const SizedBox(height: 8),
                LinearProgressIndicator(value: _packProgress[pack.id]),
                const SizedBox(height: 4),
                Text(
                  '下载中 ${(_packProgress[pack.id]! * 100).round()}%',
                  style: TextStyle(color: palette.muted, fontSize: 12),
                ),
              ] else ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    if (!pack.downloaded)
                      FilledButton.tonal(
                        key: ValueKey('voice_pack_download_${pack.id}'),
                        onPressed: () => _downloadPack(pack),
                        child: Text(pack.resumeLabel.isEmpty ? '下载' : '继续下载'),
                      )
                    else if (customization.onDeletePack != null)
                      OutlinedButton(
                        key: ValueKey('voice_pack_delete_${pack.id}'),
                        onPressed: () => _deletePack(pack),
                        child: const Text('删除'),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 10),
      ],
      const SizedBox(height: 12),
    ];
  }

  Future<void> _downloadPack(OfflinePackOption pack) async {
    final customization = widget.customization!;
    setState(() => _packProgress[pack.id] = 0);
    try {
      await customization.onDownloadPack!(pack.id, (progress) {
        if (mounted) {
          setState(() => _packProgress[pack.id] = progress.clamp(0, 1));
        }
      });
      if (!mounted) return;
      setState(() {
        _packProgress.remove(pack.id);
        _packs = [
          for (final p in _packs)
            if (p.id == pack.id)
              OfflinePackOption(
                id: p.id,
                title: p.title,
                description: p.description,
                sizeLabel: p.sizeLabel,
                downloaded: true,
              )
            else
              p,
        ];
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _packProgress.remove(pack.id));
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('下载失败：$e')));
    }
  }

  Future<void> _deletePack(OfflinePackOption pack) async {
    final customization = widget.customization!;
    await customization.onDeletePack!(pack.id);
    if (!mounted) return;
    setState(() {
      _packs = [
        for (final p in _packs)
          if (p.id == pack.id)
            OfflinePackOption(
              id: p.id,
              title: p.title,
              description: p.description,
              sizeLabel: p.sizeLabel,
              downloaded: false,
            )
          else
            p,
      ];
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final noticeText = widget.notice;
    return HomeSheetFrame(
      key: const Key('voice_settings_surface'),
      closeKey: const Key('voice_settings_close'),
      title: '声音设置',
      contentPadding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      children: [
        // 只在阅读页胶囊进来时出现：把「切真人讲书会停止跟随」说在前面。
        // 水平内边距交给 HomeSheetFrame 的 contentPadding（已是 16）。
        if (noticeText != null)
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 12),
            child: Text(
              noticeText,
              key: const Key('voice_settings_notice'),
              style: TextStyle(
                // palette 在弹层外捕获，字色与弹层底成对取，不用页面 ink。
                color: homeSheetMuted(palette),
                fontSize: 12,
                height: 1.45,
              ),
            ),
          ),
        if (widget.narrators.isNotEmpty) ...[
          const _SectionTitle('真人讲书'),
          const SizedBox(height: 12),
          for (final voice in widget.narrators) ...[
            _NarratorRow(
              voice: voice,
              selected: voice.id == widget.selectedId,
              onTap: () => widget.onSelect(voice),
            ),
            const SizedBox(height: 10),
          ],
          const SizedBox(height: 10),
        ],
        if (widget.customization != null) ..._customizationSection(context),
        if (widget.customization != null) ..._sceneSection(context),
        if (widget.customization != null) ..._offlinePackSection(context),
        if (widget.online.isNotEmpty) ...[
          _SectionTitle(widget.customization != null ? '音色' : '智能朗读'),
          const SizedBox(height: 12),
          _VoiceGrid(
            voices: widget.online,
            selectedId: _selectedForRole,
            onSelect: _selectVoice,
            onPreview: widget.customization == null ? null : _preview,
            previewingId: _previewingId,
          ),
          const SizedBox(height: 22),
        ],
      ],
    );
  }
}

class _SectionTitle extends StatelessWidget {
  final String text;

  const _SectionTitle(this.text);

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return Text(
      text,
      style: TextStyle(
        color: palette.ink,
        fontSize: 16,
        fontWeight: FontWeight.w700,
      ),
    );
  }
}

class _NarratorRow extends StatelessWidget {
  final VoiceOption voice;
  final bool selected;
  final VoidCallback onTap;

  const _NarratorRow({
    required this.voice,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return HomePressable(
      key: ValueKey('voice_option_${voice.id}'),
      semanticLabel: voice.title,
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: selected
              ? HomePalette.accent.withValues(alpha: 0.10)
              : palette.soft,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected
                ? HomePalette.accent.withValues(alpha: 0.55)
                : Colors.transparent,
          ),
        ),
        alignment: Alignment.centerLeft,
        child: Text(
          voice.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: selected ? palette.accentText : palette.ink,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class _VoiceGrid extends StatelessWidget {
  final List<VoiceOption> voices;
  final String selectedId;
  final ValueChanged<VoiceOption> onSelect;
  final ValueChanged<VoiceOption>? onPreview;
  final String? previewingId;

  const _VoiceGrid({
    required this.voices,
    required this.selectedId,
    required this.onSelect,
    this.onPreview,
    this.previewingId,
  });

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var index = 0; index < voices.length; index += 2) {
      rows.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _VoiceCard(
                voice: voices[index],
                selected: voices[index].id == selectedId,
                onSelect: onSelect,
                onPreview: onPreview,
                previewing: previewingId == voices[index].id,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: index + 1 < voices.length
                  ? _VoiceCard(
                      voice: voices[index + 1],
                      selected: voices[index + 1].id == selectedId,
                      onSelect: onSelect,
                      onPreview: onPreview,
                      previewing: previewingId == voices[index + 1].id,
                    )
                  : const SizedBox(),
            ),
          ],
        ),
      );
      if (index + 2 < voices.length) rows.add(const SizedBox(height: 12));
    }
    return Column(children: rows);
  }
}

class _VoiceCard extends StatelessWidget {
  final VoiceOption voice;
  final bool selected;
  final ValueChanged<VoiceOption> onSelect;
  final ValueChanged<VoiceOption>? onPreview;
  final bool previewing;

  const _VoiceCard({
    required this.voice,
    required this.selected,
    required this.onSelect,
    this.onPreview,
    this.previewing = false,
  });

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return HomePressable(
      key: ValueKey('voice_option_${voice.id}'),
      semanticLabel: voice.title,
      onTap: () => onSelect(voice),
      borderRadius: BorderRadius.circular(8),
      child: Container(
        height: 64,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: selected
              ? HomePalette.accent.withValues(alpha: 0.10)
              : palette.soft,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected
                ? HomePalette.accent.withValues(alpha: 0.55)
                : Colors.transparent,
          ),
        ),
        child: Stack(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                voice.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: selected
                                      ? palette.accentText
                                      : palette.ink,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            if (voice.isMultiTone) ...[
                              const SizedBox(width: 4),
                              Icon(
                                LucideIcons.audio_lines,
                                size: 14,
                                color: selected
                                    ? palette.accentText
                                    : palette.muted,
                              ),
                            ],
                          ],
                        ),
                        if (voice.description.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            voice.description,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: palette.muted,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (onPreview != null)
                    IconButton(
                      key: ValueKey('voice_preview_${voice.id}'),
                      tooltip: '试听',
                      visualDensity: VisualDensity.compact,
                      onPressed: previewing ? null : () => onPreview!(voice),
                      icon: previewing
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(
                              LucideIcons.play,
                              size: 16,
                              color: palette.muted,
                            ),
                    )
                  else if (selected)
                    _selectedCheck(palette),
                ],
              ),
            ),
            if (voice.badge.isNotEmpty)
              Positioned(
                top: 0,
                right: 0,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: HomePalette.accent.withValues(alpha: 0.12),
                    borderRadius: const BorderRadius.only(
                      topRight: Radius.circular(8),
                      bottomLeft: Radius.circular(6),
                    ),
                  ),
                  child: Text(
                    voice.badge,
                    style: TextStyle(
                      color: palette.accentText,
                      fontSize: 9,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _selectedCheck(HomePalette palette) =>
      Icon(LucideIcons.check, size: 16, color: palette.accentText);
}
