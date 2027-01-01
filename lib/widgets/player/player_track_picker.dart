import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../../services/native_player.dart';
import '../../services/player_menu_preferences.dart';
import '../../services/player_tracks.dart';
import '../../services/subtitle_online.dart';
import '../home/home_sheet.dart';

/// 轨道选择层的分段（照录屏改造批）：统一菜单的音轨/视轨/字幕
/// 三行各自只开自己那一段；缺省 all 是原「音轨与字幕」合并层。
enum PlayerTrackSection { all, audio, video, subtitles }

/// 音轨/视轨/字幕轨选择层（同步批 A8，视轨为照录屏改造批补）：
/// 打开时向宿主实时枚举轨道，点选即切、切完重新枚举刷新选中态；
/// 字幕首条恒「关闭字幕」。枚举不到任何轨道时明说「当前视频没有
/// 可选轨道」，不给假入口。
Future<void> showPlayerTrackPicker({
  required BuildContext context,
  required NativePlayer player,
  PlayerTrackSection section = PlayerTrackSection.all,

  /// 当前影片名（在线字幕按片名/番号搜索的预填词）。
  String seriesTitle = '',
}) {
  final title = switch (section) {
    PlayerTrackSection.all => '音轨与字幕',
    PlayerTrackSection.audio => '音轨',
    PlayerTrackSection.video => '视轨',
    PlayerTrackSection.subtitles => '字幕',
  };
  return showHomeSheet<void>(
    context: context,
    title: title,
    children: [
      _TrackPickerBody(
        player: player,
        section: section,
        seriesTitle: seriesTitle,
      ),
    ],
  );
}

class _TrackPickerBody extends StatefulWidget {
  const _TrackPickerBody({
    required this.player,
    required this.section,
    this.seriesTitle = '',
  });

  final NativePlayer player;
  final PlayerTrackSection section;
  final String seriesTitle;

  @override
  State<_TrackPickerBody> createState() => _TrackPickerBodyState();
}

class _TrackPickerBodyState extends State<_TrackPickerBody> {
  bool _loading = true;
  List<PlayerTrackInfo> _audio = const [];
  List<PlayerTrackInfo> _video = const [];
  List<PlayerTrackInfo> _subtitles = const [];

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final tracks = await widget.player.getTracks();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _audio = tracks.audio;
      _video = tracks.video;
      _subtitles = tracks.subtitles;
    });
  }

  Future<void> _pickAudio(TrackMenuEntry entry) async {
    await widget.player.selectAudioTrack(entry.id);
    await _reload();
  }

  Future<void> _pickVideo(TrackMenuEntry entry) async {
    await widget.player.selectVideoTrack(entry.id);
    await _reload();
  }

  Future<void> _pickSubtitle(TrackMenuEntry entry) async {
    final turningOff = entry.kind == TrackMenuKind.subtitleOff;
    await widget.player.selectSubtitleTrack(
      entry.kind == TrackMenuKind.subtitleOff ? null : entry.id,
    );
    // 选轨即改字幕显示总开关：关字幕=以后起播不自动挂，选一条=
    // 恢复默认开；只跟本次点选走，已关过的用户不强改。
    unawaited(PlayerMenuPreferences.setSubtitleVisible(!turningOff));
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    final section = widget.section;
    final showAudio =
        section == PlayerTrackSection.all ||
        section == PlayerTrackSection.audio;
    final showVideo = section == PlayerTrackSection.video;
    final showSubtitles =
        section == PlayerTrackSection.all ||
        section == PlayerTrackSection.subtitles;
    final audioMenu = buildAudioMenu(_audio);
    final videoMenu = buildVideoMenu(_video);
    final subtitleMenu = buildSubtitleMenu(_subtitles);
    final anyVisible =
        (showAudio && audioMenu.isNotEmpty) ||
        (showVideo && videoMenu.isNotEmpty) ||
        (showSubtitles && _subtitles.isNotEmpty);
    if (!anyVisible && !showSubtitles) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Text(switch (section) {
          PlayerTrackSection.audio => '当前视频没有可选的音轨',
          PlayerTrackSection.video => '当前视频没有可选的视轨',
          PlayerTrackSection.subtitles => '当前视频没有可选的字幕轨',
          PlayerTrackSection.all => '当前视频没有可选的音轨或字幕轨',
        }),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showAudio && audioMenu.isNotEmpty) ...[
          const _SectionTitle('音轨'),
          for (final entry in audioMenu)
            _TrackRow(entry: entry, onTap: () => _pickAudio(entry)),
        ],
        if (showVideo && videoMenu.isNotEmpty) ...[
          const _SectionTitle('视轨'),
          for (final entry in videoMenu)
            _TrackRow(entry: entry, onTap: () => _pickVideo(entry)),
        ],
        if (showSubtitles) ...[
          const _SectionTitle('字幕'),
          for (final entry in subtitleMenu)
            _TrackRow(entry: entry, onTap: () => _pickSubtitle(entry)),
          const _SectionTitle('在线字幕'),
          _OnlineSubtitleBlock(seriesTitle: widget.seriesTitle),
        ],
      ],
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 4),
      child: Text(
        text,
        style: Theme.of(
          context,
        ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
      ),
    );
  }
}

class _TrackRow extends StatelessWidget {
  const _TrackRow({required this.entry, required this.onTap});

  final TrackMenuEntry entry;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text(entry.label),
      trailing: entry.selected
          ? Icon(Icons.check, color: Theme.of(context).colorScheme.primary)
          : null,
      onTap: onTap,
    );
  }
}

/// 在线字幕块（字幕批）：按片名/番号搜字幕库/射手网/Subhd，
/// 点选下载解压挂载；本地文件导入兜底；已挂载时给开关/延迟/
/// 字号微调与卸载。
class _OnlineSubtitleBlock extends StatefulWidget {
  const _OnlineSubtitleBlock({required this.seriesTitle});

  final String seriesTitle;

  @override
  State<_OnlineSubtitleBlock> createState() => _OnlineSubtitleBlockState();
}

class _OnlineSubtitleBlockState extends State<_OnlineSubtitleBlock> {
  final _service = OnlineSubtitleService();
  late final TextEditingController _keyword = TextEditingController(
    text: widget.seriesTitle,
  );
  bool _busy = false;
  String _status = '';
  List<OnlineSubtitle> _results = const [];

  @override
  void dispose() {
    _keyword.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    setState(() {
      _busy = true;
      _status = '搜索中…';
    });
    try {
      final results = await _service.searchAll(_keyword.text);
      if (!mounted) return;
      setState(() {
        _results = results;
        _status = results.isEmpty ? '三站都没搜到，换个关键词试试' : '共 ${results.length} 条';
      });
    } catch (e) {
      if (mounted) setState(() => _status = '搜索失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 挂载/调整后记站点快照（偏移按站记忆+选中源，换集恢复）。
  void _recordSnapshot(MountedSubtitle mountedSub) {
    unawaited(
      SubtitleSiteMemory.recordMounted(
        mountedSub,
        keyword: AutoSubtitle.keywordForTitle(widget.seriesTitle),
      ),
    );
  }

  /// 开关/偏移/字号调整：即时生效并落站点快照。
  void _updateMounted(MountedSubtitle next) {
    mountedSubtitle.value = next;
    AutoSubtitle.noteMountedForTitle(widget.seriesTitle);
    _recordSnapshot(next);
  }

  Future<void> _download(OnlineSubtitle sub) async {
    setState(() {
      _busy = true;
      _status = '下载 ${sub.site.label} 字幕…';
    });
    try {
      final mountedSub = await _service.download(sub);
      // 手动选的字幕也核对后写入字幕库（番号片）：下次同
      // 番号起播直接从库挂，不用再搜再选。
      final keyword = AutoSubtitle.keywordForTitle(widget.seriesTitle);
      if (isJavCodeKeyword(keyword)) {
        unawaited(
          SubtitleLibrary.storeMounted(
            SubtitleWorkInfo(code: keyword, title: widget.seriesTitle),
            mountedSub,
            candidate: sub,
          ),
        );
      }
      mountedSubtitle.value = mountedSub;
      AutoSubtitle.noteMountedForTitle(widget.seriesTitle);
      _recordSnapshot(mountedSub);
      if (mounted) {
        setState(() => _status = '已挂载：${mountedSub.name}');
      }
    } catch (e) {
      if (mounted) setState(() => _status = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importLocal() async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: '字幕',
          extensions: ['srt', 'ass', 'ssa', 'vtt', 'zip'],
        ),
      ],
    );
    if (file == null) return;
    setState(() {
      _busy = true;
      _status = '导入本地字幕…';
    });
    try {
      final mountedSub = await _service.importLocalFile(file.path);
      final keyword = AutoSubtitle.keywordForTitle(widget.seriesTitle);
      if (isJavCodeKeyword(keyword)) {
        unawaited(
          SubtitleLibrary.storeMounted(
            SubtitleWorkInfo(code: keyword, title: widget.seriesTitle),
            mountedSub,
            site: 'local',
          ),
        );
      }
      mountedSubtitle.value = mountedSub;
      AutoSubtitle.noteMountedForTitle(widget.seriesTitle);
      _recordSnapshot(mountedSub);
      if (mounted) setState(() => _status = '已挂载：${mountedSub.name}');
    } catch (e) {
      if (mounted) setState(() => _status = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<MountedSubtitle?>(
      valueListenable: mountedSubtitle,
      builder: (context, mounted, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (mounted != null) ...[
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.subtitles),
                title: Text(mounted.name, maxLines: 1),
                subtitle: Text(
                  '延迟 ${(mounted.delayMs / 1000).toStringAsFixed(1)}s · '
                  '字号 ${mounted.fontScale.toStringAsFixed(1)}x',
                ),
                trailing: Switch(
                  value: mounted.enabled,
                  onChanged: (v) =>
                      _updateMounted(mounted.copyWith(enabled: v)),
                ),
              ),
              Row(
                children: [
                  TextButton(
                    onPressed: () => _updateMounted(
                      mounted.copyWith(delayMs: mounted.delayMs - 500),
                    ),
                    child: const Text('提前0.5s'),
                  ),
                  TextButton(
                    onPressed: () => _updateMounted(
                      mounted.copyWith(delayMs: mounted.delayMs + 500),
                    ),
                    child: const Text('延后0.5s'),
                  ),
                  TextButton(
                    onPressed: () => _updateMounted(
                      mounted.copyWith(
                        fontScale: (mounted.fontScale - 0.1).clamp(0.6, 2.0),
                      ),
                    ),
                    child: const Text('字号-'),
                  ),
                  TextButton(
                    onPressed: () => _updateMounted(
                      mounted.copyWith(
                        fontScale: (mounted.fontScale + 0.1).clamp(0.6, 2.0),
                      ),
                    ),
                    child: const Text('字号+'),
                  ),
                  TextButton(
                    onPressed: () {
                      AutoSubtitle.clearMounted();
                      // 卸载清快照源（换集不重挂），偏移记忆保留。
                      unawaited(SubtitleSiteMemory.clearSource());
                    },
                    child: const Text('卸载'),
                  ),
                ],
              ),
            ],
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _keyword,
                    decoration: const InputDecoration(
                      hintText: '片名 / 番号',
                      isDense: true,
                    ),
                    onSubmitted: (_) => _search(),
                  ),
                ),
                TextButton(
                  onPressed: _busy ? null : _search,
                  child: const Text('搜索字幕'),
                ),
                TextButton(
                  onPressed: _busy ? null : _importLocal,
                  child: const Text('本地导入'),
                ),
              ],
            ),
            if (_status.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  _status,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            for (final sub in _results)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Chip(
                  label: Text(sub.site.label),
                  visualDensity: VisualDensity.compact,
                ),
                title: Text(sub.label, maxLines: 2),
                subtitle: sub.release.isEmpty
                    ? null
                    : Text(sub.release, maxLines: 1),
                onTap: _busy ? null : () => _download(sub),
              ),
          ],
        );
      },
    );
  }
}
