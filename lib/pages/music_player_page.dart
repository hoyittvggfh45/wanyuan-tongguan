import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../services/local_media_proxy.dart';
import '../services/music_library_store.dart';
import '../services/music_player.dart';
import '../services/poster_cache.dart';
import '../services/shell_proxy_url.dart';

/// 音乐自带全屏播放页（2026-12-16 用户令：照麦动横屏改
/// 竖屏、音乐自带播放器、不进听书界面）。
///
/// 版式借麦动点歌台的组织方式自研竖屏：大封面唱片、歌名
/// 歌手、歌词（源真回才显示）、进度、播放模式/上下首/
/// 暂停、已点队列。代码不搬麦动，不内置第三方曲库。
typedef MusicLyricsLoader = Future<String> Function(MusicTrack track);

class MusicPlayerPage extends StatefulWidget {
  const MusicPlayerPage({
    super.key,
    required this.controller,
    this.lyricsLoader,
    this.isFavorite,
    this.onToggleFavorite,
  });

  final MusicPlayerController controller;
  final MusicLyricsLoader? lyricsLoader;
  final bool Function(MusicTrack track)? isFavorite;
  final Future<void> Function(MusicTrack track)? onToggleFavorite;

  @override
  State<MusicPlayerPage> createState() => _MusicPlayerPageState();
}

class _MusicPlayerPageState extends State<MusicPlayerPage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 24),
  );
  List<MusicLyricLine> _lyrics = const [];
  String _lyricsKey = '';
  double? _dragValue;

  MusicPlayerController get _player => widget.controller;

  @override
  void initState() {
    super.initState();
    _player.addListener(_onPlayerChanged);
    _syncSpin();
    unawaited(_loadLyrics());
  }

  @override
  void dispose() {
    _player.removeListener(_onPlayerChanged);
    _spin.dispose();
    super.dispose();
  }

  void _onPlayerChanged() {
    if (!mounted) return;
    _syncSpin();
    final key = _player.current?.key ?? '';
    if (key != _lyricsKey) unawaited(_loadLyrics());
    setState(() {});
  }

  void _syncSpin() {
    if (_player.playing) {
      if (!_spin.isAnimating) _spin.repeat();
    } else {
      _spin.stop();
    }
  }

  Future<void> _loadLyrics() async {
    final track = _player.current;
    _lyricsKey = track?.key ?? '';
    if (track == null || widget.lyricsLoader == null) {
      _lyrics = const [];
      return;
    }
    final key = track.key;
    String raw = '';
    try {
      raw = await widget.lyricsLoader!(track);
    } catch (_) {
      raw = '';
    }
    if (!mounted || _player.current?.key != key) return;
    setState(() => _lyrics = parseLrc(raw));
  }

  String _fmt(Duration value) {
    final total = value.inSeconds;
    final mm = (total ~/ 60).toString().padLeft(2, '0');
    final ss = (total % 60).toString().padLeft(2, '0');
    return '$mm:$ss';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final track = _player.current;
    return Scaffold(
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              scheme.primaryContainer.withValues(alpha: 0.85),
              scheme.surface,
            ],
          ),
        ),
        child: SafeArea(
          child: track == null
              ? const Center(child: Text('还没有正在播放的歌曲'))
              : Column(
                  children: [
                    _topBar(scheme, track),
                    Expanded(child: _stage(scheme, track)),
                    _progress(scheme),
                    _controls(scheme, track),
                    const SizedBox(height: 18),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _topBar(ColorScheme scheme, MusicTrack track) {
    final favorite = widget.isFavorite?.call(track) ?? false;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
      child: Row(
        children: [
          IconButton(
            key: const ValueKey('music_player_close'),
            tooltip: '收起播放器',
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(LucideIcons.chevron_down),
          ),
          Expanded(
            child: Column(
              children: [
                const Text(
                  '音乐播放器',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
                ),
                Text(
                  track.sourceLabel.isEmpty ? '本地歌曲' : track.sourceLabel,
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          if (widget.onToggleFavorite != null)
            IconButton(
              key: const ValueKey('music_player_favorite'),
              tooltip: favorite ? '取消收藏' : '收藏',
              onPressed: () async {
                await widget.onToggleFavorite!(track);
                if (mounted) setState(() {});
              },
              icon: Icon(
                LucideIcons.heart,
                color: favorite ? scheme.primary : null,
              ),
            )
          else
            const SizedBox(width: 48),
        ],
      ),
    );
  }

  Widget _stage(ColorScheme scheme, MusicTrack track) {
    final lyricIndex = lyricIndexAt(_lyrics, _player.position);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(28, 18, 28, 8),
      child: Column(
        children: [
          RotationTransition(
            turns: _spin,
            child: Container(
              width: 248,
              height: 248,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: scheme.surfaceContainerHighest,
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.25),
                    blurRadius: 28,
                    offset: const Offset(0, 12),
                  ),
                ],
              ),
              padding: const EdgeInsets.all(10),
              child: ClipOval(child: _coverImage(scheme, track)),
            ),
          ),
          const SizedBox(height: 26),
          Text(
            track.title,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 23, fontWeight: FontWeight.w800),
          ),
          if (track.subtitle.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              track.subtitle,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 14),
            ),
          ],
          if (_player.error != null) ...[
            const SizedBox(height: 12),
            Text(
              _player.error!,
              textAlign: TextAlign.center,
              style: TextStyle(color: scheme.error),
            ),
          ],
          if (_lyrics.isNotEmpty) ...[
            const SizedBox(height: 20),
            for (
              var i = (lyricIndex - 1).clamp(0, _lyrics.length - 1);
              i <= (lyricIndex + 1).clamp(0, _lyrics.length - 1);
              i++
            )
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Text(
                  _lyrics[i].text,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: i == lyricIndex
                      ? TextStyle(
                          color: scheme.primary,
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        )
                      : TextStyle(color: scheme.onSurfaceVariant, fontSize: 14),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _coverImage(ColorScheme scheme, MusicTrack track) {
    final fallback = Container(
      color: scheme.primaryContainer,
      alignment: Alignment.center,
      child: Icon(LucideIcons.disc_3, size: 96, color: scheme.primary),
    );
    if (track.cover.isEmpty) return fallback;
    final resolved = resolveCoverUrl(
      track.cover,
      proxyBase: LocalMediaProxy.instance.baseUrl,
      extraHeaders: track.coverHeaders,
    );
    if (resolved.url.isEmpty) return fallback;
    return CachedNetworkImage(
      fit: BoxFit.cover,
      cacheManager: PosterCache.instance,
      imageUrl: resolved.url,
      httpHeaders: resolved.headers,
      placeholder: (_, _) => fallback,
      errorWidget: (_, _, _) => fallback,
    );
  }

  Widget _progress(ColorScheme scheme) {
    final duration = _player.duration;
    final maxMs = duration.inMilliseconds.toDouble();
    final value = (_dragValue ?? _player.position.inMilliseconds.toDouble())
        .clamp(0.0, maxMs <= 0 ? 1.0 : maxMs);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 4, 24, 0),
      child: Column(
        children: [
          Slider(
            key: const ValueKey('music_player_progress'),
            value: maxMs <= 0 ? 0 : value,
            max: maxMs <= 0 ? 1 : maxMs,
            onChanged: maxMs <= 0
                ? null
                : (v) => setState(() => _dragValue = v),
            onChangeEnd: maxMs <= 0
                ? null
                : (v) async {
                    setState(() => _dragValue = null);
                    await _player.seek(Duration(milliseconds: v.round()));
                  },
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                _fmt(Duration(milliseconds: value.round())),
                style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
              ),
              Text(
                _fmt(duration),
                style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _controls(ColorScheme scheme, MusicTrack track) {
    final modeIcon = switch (_player.mode) {
      MusicPlaybackMode.sequence => LucideIcons.repeat,
      MusicPlaybackMode.repeatOne => LucideIcons.repeat_1,
      MusicPlaybackMode.shuffle => LucideIcons.shuffle,
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          IconButton(
            key: const ValueKey('music_player_mode'),
            tooltip: _player.mode.label,
            onPressed: () {
              _player.cycleMode();
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(_player.mode.label),
                  duration: const Duration(seconds: 1),
                ),
              );
            },
            icon: Icon(modeIcon, color: scheme.primary),
          ),
          IconButton(
            key: const ValueKey('music_player_previous'),
            tooltip: '上一首',
            iconSize: 34,
            onPressed: () => unawaited(_player.previous()),
            icon: const Icon(LucideIcons.skip_back),
          ),
          FilledButton(
            key: const ValueKey('music_player_toggle'),
            style: FilledButton.styleFrom(
              shape: const CircleBorder(),
              padding: const EdgeInsets.all(18),
            ),
            onPressed: () => unawaited(_player.toggle()),
            child: _player.loading && !_player.playing
                ? const SizedBox(
                    width: 30,
                    height: 30,
                    child: CircularProgressIndicator(strokeWidth: 3),
                  )
                : Icon(
                    _player.playing ? LucideIcons.pause : LucideIcons.play,
                    size: 30,
                  ),
          ),
          IconButton(
            key: const ValueKey('music_player_next'),
            tooltip: '下一首',
            iconSize: 34,
            onPressed: () => unawaited(_player.next()),
            icon: const Icon(LucideIcons.skip_forward),
          ),
          IconButton(
            key: const ValueKey('music_player_queue'),
            tooltip: '播放队列',
            onPressed: _showQueue,
            icon: const Icon(LucideIcons.list_music),
          ),
        ],
      ),
    );
  }

  void _showQueue() {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) {
        final queue = _player.queue;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Row(
                  children: [
                    Text(
                      '播放队列 · ${queue.length} 首',
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      _player.mode.label,
                      style: TextStyle(
                        color: Theme.of(
                          sheetContext,
                        ).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: queue.length,
                  itemBuilder: (_, index) {
                    final item = queue[index];
                    final current = index == _player.index;
                    return ListTile(
                      leading: Icon(
                        current ? LucideIcons.audio_lines : LucideIcons.disc_3,
                        color: current
                            ? Theme.of(sheetContext).colorScheme.primary
                            : null,
                      ),
                      title: Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: current
                              ? FontWeight.w800
                              : FontWeight.w500,
                        ),
                      ),
                      subtitle: item.subtitle.isEmpty
                          ? null
                          : Text(
                              item.subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        unawaited(_player.playQueue(queue, index));
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
