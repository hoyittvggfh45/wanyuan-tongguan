import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../models/media_item.dart';
import '../services/builtin_music.dart';
import '../services/drama_site_content.dart';
import '../services/drama_sites.dart';
import '../services/drama_site_play.dart';
import '../services/local_media_proxy.dart';
import '../services/music_library_store.dart';
import '../services/music_player.dart';
import '../services/poster_cache.dart';
import '../services/shell_proxy_url.dart';
import '../services/source_registry.dart';
import 'music_player_page.dart';
import 'player_page.dart';
import 'source_management_page.dart';

/// 音乐页签（2026-12-16 用户令：麦动 KTV 源码竖屏合并、
/// 新增音乐页签）。
///
/// 麦动是 Android TV 横屏点歌台；这里按它的点歌组织方式
/// 自研竖屏版：顶部搜索、音乐源/分类切换、点歌列表、已点
/// 队列（顶歌/调整/删除/清空）、收藏、本地歌曲导入。歌曲
/// 来自内置音乐源（酷我/网易云/洛雪，纯 Dart 随热补丁
/// 下发）、用户已安装的音乐源（ContentType.music）与本地
/// 文件，不内置麦动的第三方曲库与取歌协议，代码也不搬
/// 上游。点歌进音乐自带播放器（底部播放条+全屏播放页，
/// 上下首/暂停/进度/播放模式齐），不再进听书界面
/// （2026-12-16 用户令）；本地 KTV 视频仍进视频播放器。
typedef MusicEntriesLoader = Future<List<SourceEntry>> Function();
typedef MusicClientResolver =
    Future<DramaSiteContentClient?> Function(String siteId);
typedef MusicTrackOpener =
    Future<void> Function(BuildContext context, MusicTrack track);
typedef MusicLocalPicker = Future<List<MusicTrack>> Function();

enum _MusicSection { browse, queue, favorites }

class MusicPage extends StatefulWidget {
  const MusicPage({
    super.key,
    this.entriesLoader,
    this.clientResolver,
    this.store,
    this.localPicker,
    this.trackOpener,
    this.playerController,
  });

  /// 测试注入缝；生产走登记表/本地文件选择/既有播放链。
  final MusicEntriesLoader? entriesLoader;
  final MusicClientResolver? clientResolver;
  final MusicLibraryStore? store;
  final MusicLocalPicker? localPicker;
  final MusicTrackOpener? trackOpener;

  /// 测试注入缝；生产自建，取流走内置源/站点现取、本地直达。
  final MusicPlayerController? playerController;

  @override
  State<MusicPage> createState() => _MusicPageState();
}

class _MusicPageState extends State<MusicPage> {
  static const _allSource = '__all__';
  static const _localSource = '__local__';

  final TextEditingController _searchController = TextEditingController();
  MusicLibraryState _library = const MusicLibraryState();
  List<SourceEntry> _entries = const [];
  List<DramaSiteCategory> _categories = const [];
  List<MusicTrack> _tracks = const [];
  _MusicSection _section = _MusicSection.browse;
  String _sourceId = _allSource;
  String _categoryId = '';
  String _query = '';
  int _page = 1;
  bool _hasMore = false;
  bool _loading = true;
  bool _loadingMore = false;
  String? _error;

  MusicLibraryStore get _store => widget.store ?? MusicLibraryStore.instance;

  late final MusicPlayerController _player =
      widget.playerController ??
      MusicPlayerController(resolver: _resolveTrackUrl);

  Future<String> _resolveTrackUrl(MusicTrack track) async {
    if (track.isLocal) return Uri.file(track.localPath).toString();
    final client = await _clientFor(track.siteId);
    if (client == null) throw StateError('该音乐源当前不可用');
    // 与内置听书同路过头信息代理：直链带 Referer/UA 时原生
    // 播放器不带头直取会 403；酷我/洛雪直链不带头表，
    // _proxyIfNeeded 空头表原样放行直达播放器。
    final source = await engineAudioSourceOf(
      client,
      track.siteId,
      track.itemId,
      Chapter(itemId: track.itemId, title: track.title, volumeName: '音乐'),
    );
    return source.url;
  }

  @override
  void initState() {
    super.initState();
    _player.addListener(_onPlayerChanged);
    unawaited(_load());
  }

  void _onPlayerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _player.removeListener(_onPlayerChanged);
    if (widget.playerController == null) _player.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<List<SourceEntry>> _loadEntries() async {
    if (widget.entriesLoader != null) return widget.entriesLoader!();
    // 内置音乐源恒在（2026-12-16 用户令内置打补丁）：不依赖
    // 插件市场安装，登记表读失败也先给内置源，不落回只有
    // 本地歌曲。
    var installed = const <SourceEntry>[];
    try {
      await SourceRegistry.instance.load();
      final entries = await SourceRegistry.instance
          .customWithBundledRosterFallback();
      installed = [
        for (final entry in entries)
          if (entry.enabled &&
              entry.contentType == ContentType.music &&
              !isBuiltinMusicSite(entry.id))
            entry,
      ];
    } catch (_) {
      installed = const [];
    }
    return [...builtinMusicEntries, ...installed];
  }

  Future<DramaSiteContentClient?> _clientFor(String siteId) {
    final resolver = widget.clientResolver;
    if (resolver != null) return resolver(siteId);
    final builtin = builtinMusicClientFor(siteId);
    if (builtin != null) return Future.value(builtin);
    return SourceRegistry.instance.clientFor(siteId);
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final results = await Future.wait<Object>([
        _store.load(),
        _loadEntries(),
      ]);
      if (!mounted) return;
      _library = results[0] as MusicLibraryState;
      _entries = results[1] as List<SourceEntry>;
      if (_entries.isEmpty) {
        _sourceId = _localSource;
      } else if (_entries.any((e) => e.id == builtinMusicKuwoId)) {
        // 默认直进内置酷我，分类条立刻可见；全部聚合要等
        // 每家都回，慢源会拖住首屏，用户可手动切全部。
        _sourceId = builtinMusicKuwoId;
      } else if (_entries.length == 1) {
        _sourceId = _entries.single.id;
      }
      await _loadBrowse(reset: true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '音乐区加载失败：$e';
      });
    }
  }

  Future<void> _saveLibrary() async {
    await _store.save(_library);
  }

  MusicTrack _trackOf(SourceEntry entry, DramaSiteItem item) => MusicTrack(
    title: item.title,
    subtitle: item.remark.isNotEmpty ? item.remark : item.category,
    cover: item.cover,
    coverHeaders: item.picHeaders,
    siteId: entry.id,
    siteName: entry.name,
    itemId: item.id,
  );

  Future<List<MusicTrack>> _catalogOf(SourceEntry entry) async {
    final client = await _clientFor(entry.id);
    if (client == null) return const [];
    var categoryId = '';
    try {
      final categories = await client.categories().timeout(
        const Duration(seconds: 20),
      );
      if (categories.isNotEmpty) categoryId = categories.first.id;
    } catch (_) {
      // 分类取不到就试站默认目录，不整站放弃。
    }
    final page = await client
        .catalog(categoryId, 1)
        .timeout(const Duration(seconds: 30));
    return [
      for (final item in page.items)
        if (!item.isFolder) _trackOf(entry, item),
    ];
  }

  Future<List<MusicTrack>> _searchOf(SourceEntry entry, String query) async {
    final client = await _clientFor(entry.id);
    if (client == null) return const [];
    final items = await client
        .search(query)
        .timeout(const Duration(seconds: 30));
    return [
      for (final item in items)
        if (!item.isFolder) _trackOf(entry, item),
    ];
  }

  List<MusicTrack> _dedupe(Iterable<MusicTrack> tracks) {
    final seen = <String>{};
    return [
      for (final track in tracks)
        if (seen.add(track.key)) track,
    ];
  }

  Future<void> _loadBrowse({required bool reset}) async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
      if (reset) {
        _page = 1;
        _hasMore = false;
      }
    });
    try {
      if (_sourceId == _localSource) {
        final query = _query.trim().toLowerCase();
        _tracks = [
          for (final track in _library.localTracks)
            if (query.isEmpty || track.title.toLowerCase().contains(query))
              track,
        ];
        _categories = const [];
        _hasMore = false;
      } else if (_sourceId == _allSource) {
        _categories = const [];
        final lists = await Future.wait([
          for (final entry in _entries)
            (_query.trim().isEmpty
                    ? _catalogOf(entry)
                    : _searchOf(entry, _query.trim()))
                .catchError((_) => const <MusicTrack>[]),
        ]);
        _tracks = _dedupe(lists.expand((list) => list));
        _hasMore = false;
      } else {
        final entry = _entries.where((e) => e.id == _sourceId).firstOrNull;
        if (entry == null) {
          _tracks = const [];
          _categories = const [];
          _hasMore = false;
        } else {
          final client = await _clientFor(entry.id);
          if (client == null) throw StateError('该音乐源当前不可用');
          if (_query.trim().isNotEmpty) {
            _tracks = _dedupe(await _searchOf(entry, _query.trim()));
            _hasMore = false;
          } else {
            try {
              _categories = await client.categories().timeout(
                const Duration(seconds: 20),
              );
            } catch (_) {
              _categories = const [];
            }
            if (_categoryId.isEmpty && _categories.isNotEmpty) {
              _categoryId = _categories.first.id;
            }
            final page = await client
                .catalog(_categoryId, 1)
                .timeout(const Duration(seconds: 30));
            _tracks = _dedupe([
              for (final item in page.items)
                if (!item.isFolder) _trackOf(entry, item),
            ]);
            _hasMore = page.hasMore;
          }
        }
      }
      if (!mounted) return;
      setState(() => _loading = false);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _tracks = const [];
        _error = e is StateError ? e.message : '加载失败，请重试';
      });
    }
  }

  Future<void> _loadMore() async {
    if (_loadingMore || !_hasMore) return;
    final entry = _entries.where((e) => e.id == _sourceId).firstOrNull;
    if (entry == null) return;
    setState(() => _loadingMore = true);
    try {
      final client = await _clientFor(entry.id);
      if (client == null) throw StateError('该音乐源当前不可用');
      final next = _page + 1;
      final page = await client
          .catalog(_categoryId, next)
          .timeout(const Duration(seconds: 30));
      if (!mounted) return;
      setState(() {
        _page = next;
        _hasMore = page.hasMore;
        _tracks = _dedupe([
          ..._tracks,
          for (final item in page.items)
            if (!item.isFolder) _trackOf(entry, item),
        ]);
      });
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('加载更多失败，请重试')));
      }
    } finally {
      if (mounted) setState(() => _loadingMore = false);
    }
  }

  Future<void> _runSearch() async {
    _query = _searchController.text.trim();
    _section = _MusicSection.browse;
    await _loadBrowse(reset: true);
  }

  Future<void> _pickSource(String sourceId) async {
    if (_sourceId == sourceId) return;
    setState(() {
      _sourceId = sourceId;
      _categoryId = '';
      _section = _MusicSection.browse;
    });
    await _loadBrowse(reset: true);
  }

  Future<List<MusicTrack>> _pickLocalTracks() async {
    if (widget.localPicker != null) return widget.localPicker!();
    const group = XTypeGroup(
      label: '歌曲',
      extensions: [
        'mp3',
        'm4a',
        'aac',
        'flac',
        'ogg',
        'wav',
        'mp4',
        'mkv',
        'mov',
        'avi',
        'ts',
        'm2ts',
      ],
    );
    final files = await openFiles(acceptedTypeGroups: [group]);
    return [
      for (final file in files)
        if (file.path.isNotEmpty && isMusicLocalFileName(file.name))
          MusicTrack(
            title: musicLocalTitle(file.name),
            subtitle: file.name,
            localPath: file.path,
          ),
    ];
  }

  Future<void> _importLocal() async {
    final picked = await _pickLocalTracks();
    if (!mounted || picked.isEmpty) return;
    final merged = _dedupe([...picked, ..._library.localTracks]);
    setState(() {
      _library = _library.copyWith(localTracks: merged);
      _sourceId = _localSource;
      _section = _MusicSection.browse;
    });
    await _saveLibrary();
    await _loadBrowse(reset: true);
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已导入 ${picked.length} 首本地歌曲')));
    }
  }

  Future<void> _enqueue(MusicTrack track) async {
    final result = enqueueMusicTrack(_library.queue, track);
    if (!result.added) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('这首已经在已点队列里')));
      return;
    }
    setState(() => _library = _library.copyWith(queue: result.queue));
    await _saveLibrary();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已点歌，队列共 ${result.queue.length} 首')),
      );
    }
  }

  Future<void> _toggleFavorite(MusicTrack track) async {
    final favorites = _library.isFavorite(track)
        ? [
            for (final item in _library.favorites)
              if (item.key != track.key) item,
          ]
        : [track, ..._library.favorites];
    setState(() => _library = _library.copyWith(favorites: favorites));
    await _saveLibrary();
  }

  bool _isVideoLocal(MusicTrack track) {
    final name = track.localPath.toLowerCase();
    return name.endsWith('.mp4') ||
        name.endsWith('.mkv') ||
        name.endsWith('.mov') ||
        name.endsWith('.avi') ||
        name.endsWith('.ts') ||
        name.endsWith('.m2ts');
  }

  /// 点歌进音乐自带播放器（2026-12-16 用户令不再进听书
  /// 界面）：当前列表整队入播放队列，底部播放条常驻，
  /// 点播放条进全屏播放页；本地 KTV 视频仍走视频播放器。
  Future<void> _openTrack(MusicTrack track, {List<MusicTrack>? queue}) async {
    final opener = widget.trackOpener;
    if (opener != null) {
      await opener(context, track);
      return;
    }
    if (track.isLocal && _isVideoLocal(track)) {
      await _openLocalVideo(track, queue: queue);
      return;
    }
    final pool = queue ?? _tracks;
    final playable = [
      for (final item in pool)
        if (!(item.isLocal && _isVideoLocal(item))) item,
    ];
    final tracks = playable.any((item) => item.key == track.key)
        ? playable
        : [track, ...playable];
    final start = tracks.indexWhere((item) => item.key == track.key);
    await _player.playQueue(tracks, start < 0 ? 0 : start);
    if (!mounted) return;
    if (_player.error != null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(_player.error!)));
    }
  }

  Future<void> _openLocalVideo(
    MusicTrack track, {
    List<MusicTrack>? queue,
  }) async {
    final pool = queue ?? _library.localTracks;
    final tracks = [
      for (final item in pool)
        if (item.isLocal && _isVideoLocal(item)) item,
    ];
    final list = tracks.isEmpty ? [track] : tracks;
    final start = list.indexWhere((item) => item.key == track.key);
    final chapters = [
      for (final item in list)
        Chapter(itemId: item.key, title: item.title, volumeName: '音乐'),
    ];
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerPage(
          bookId: 'music-local-video',
          kind: 'video',
          title: track.title,
          eps: chapters,
          startIndex: start < 0 ? 0 : start,
          contentLoader: (chapter) async {
            final item = list.firstWhere(
              (candidate) => candidate.key == chapter.itemId,
              orElse: () => track,
            );
            return <String, dynamic>{
              'video_url': Uri.file(item.localPath).toString(),
            };
          },
        ),
      ),
    );
  }

  void _openPlayerPage() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MusicPlayerPage(
          controller: _player,
          lyricsLoader: (track) => track.isLocal
              ? Future.value('')
              : fetchBuiltinMusicLyrics(track.siteId, track.itemId),
          isFavorite: _library.isFavorite,
          onToggleFavorite: _toggleFavorite,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            // 顶部不挂「返回选择页签」黑底条（2026-12-16 用户报
            // 音乐顶部那个怎么回来了）：各区顶部黑底返回条已删，
            // 返回走底栏，音乐页与点播/网盘等区同口径。
            _header(scheme),
            _sourceStrip(scheme),
            if (_categories.isNotEmpty && _section == _MusicSection.browse)
              _categoryStrip(scheme),
            _sectionStrip(scheme),
            Expanded(child: _body(scheme)),
            if (_player.hasTrack) _playbackBar(scheme),
          ],
        ),
      ),
    );
  }

  /// 底部自带播放条（麦动竖屏点歌台口径）：封面/歌名/
  /// 暂停/下一首，点条进全屏播放页，进度细线贴条顶。
  Widget _playbackBar(ColorScheme scheme) {
    final track = _player.current!;
    final duration = _player.duration;
    final fraction = duration.inMilliseconds <= 0
        ? 0.0
        : (_player.position.inMilliseconds / duration.inMilliseconds).clamp(
            0.0,
            1.0,
          );
    return Material(
      color: scheme.surfaceContainerHighest,
      child: InkWell(
        key: const ValueKey('music_playback_bar'),
        onTap: _openPlayerPage,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            LinearProgressIndicator(
              value: fraction,
              minHeight: 2,
              backgroundColor: scheme.surfaceContainerHighest,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
              child: Row(
                children: [
                  _cover(scheme, track),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          track.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w800),
                        ),
                        Text(
                          _player.error ??
                              (track.subtitle.isNotEmpty
                                  ? track.subtitle
                                  : track.sourceLabel),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: _player.error != null
                                ? scheme.error
                                : scheme.onSurfaceVariant,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('music_bar_toggle'),
                    tooltip: _player.playing ? '暂停' : '播放',
                    onPressed: () => unawaited(_player.toggle()),
                    icon: _player.loading && !_player.playing
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(strokeWidth: 2.5),
                          )
                        : Icon(
                            _player.playing
                                ? LucideIcons.pause
                                : LucideIcons.play,
                          ),
                  ),
                  IconButton(
                    key: const ValueKey('music_bar_next'),
                    tooltip: '下一首',
                    onPressed: () => unawaited(_player.next()),
                    icon: const Icon(LucideIcons.skip_forward),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _header(ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(LucideIcons.disc_3, color: scheme.primary, size: 28),
              const SizedBox(width: 8),
              const Text(
                '音乐',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800),
              ),
              const SizedBox(width: 8),
              Text(
                '竖屏点歌台',
                style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
              ),
              const Spacer(),
              IconButton(
                key: const ValueKey('music_import_local'),
                tooltip: '导入本地歌曲',
                onPressed: _importLocal,
                icon: const Icon(LucideIcons.folder_plus),
              ),
              IconButton(
                key: const ValueKey('music_refresh'),
                tooltip: '刷新',
                onPressed: () => _loadBrowse(reset: true),
                icon: const Icon(LucideIcons.refresh_cw),
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('music_search_field'),
            controller: _searchController,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _runSearch(),
            decoration: InputDecoration(
              hintText: '搜歌名、歌手',
              prefixIcon: const Icon(LucideIcons.search),
              suffixIcon: IconButton(
                key: const ValueKey('music_search_button'),
                tooltip: '搜索',
                onPressed: _runSearch,
                icon: const Icon(LucideIcons.arrow_right),
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              isDense: true,
            ),
          ),
        ],
      ),
    );
  }

  Widget _sourceStrip(ColorScheme scheme) {
    final chips = <({String id, String label})>[
      if (_entries.isNotEmpty) (id: _allSource, label: '全部音乐源'),
      for (final entry in _entries) (id: entry.id, label: entry.name),
      (id: _localSource, label: '本地歌曲'),
    ];
    return SizedBox(
      height: 42,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        scrollDirection: Axis.horizontal,
        itemCount: chips.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final chip = chips[index];
          return ChoiceChip(
            key: ValueKey('music_source_${chip.id}'),
            label: Text(chip.label),
            selected: _sourceId == chip.id,
            onSelected: (_) => _pickSource(chip.id),
          );
        },
      ),
    );
  }

  Widget _categoryStrip(ColorScheme scheme) {
    return SizedBox(
      height: 40,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        scrollDirection: Axis.horizontal,
        itemCount: _categories.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final category = _categories[index];
          return ChoiceChip(
            key: ValueKey('music_category_${category.id}'),
            label: Text(category.displayName),
            selected: _categoryId == category.id,
            onSelected: (_) async {
              setState(() => _categoryId = category.id);
              await _loadBrowse(reset: true);
            },
          );
        },
      ),
    );
  }

  Widget _sectionStrip(ColorScheme scheme) {
    Widget segment(_MusicSection section, String label, IconData icon) {
      final selected = _section == section;
      return Expanded(
        child: InkWell(
          key: ValueKey('music_section_${section.name}'),
          borderRadius: BorderRadius.circular(14),
          onTap: () => setState(() => _section = section),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 9),
            decoration: BoxDecoration(
              color: selected
                  ? scheme.primaryContainer
                  : scheme.surfaceContainerHighest.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 17),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: TextStyle(
                    fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Row(
        children: [
          segment(_MusicSection.browse, '点歌', LucideIcons.list_music),
          const SizedBox(width: 8),
          segment(
            _MusicSection.queue,
            '已点 ${_library.queue.length}',
            LucideIcons.list_ordered,
          ),
          const SizedBox(width: 8),
          segment(_MusicSection.favorites, '收藏', LucideIcons.heart),
        ],
      ),
    );
  }

  Widget _body(ColorScheme scheme) {
    return switch (_section) {
      _MusicSection.browse => _browseBody(scheme),
      _MusicSection.queue => _queueBody(scheme),
      _MusicSection.favorites => _trackList(
        scheme,
        _library.favorites,
        emptyTitle: '还没有收藏歌曲',
        emptyMessage: '在点歌列表点爱心，歌曲会收在这里。',
      ),
    };
  }

  Widget _browseBody(ColorScheme scheme) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return _empty(
        scheme,
        title: '没加载出来',
        message: _error!,
        actionLabel: '重试',
        onAction: () => _loadBrowse(reset: true),
      );
    }
    if (_tracks.isEmpty) {
      if (_sourceId == _localSource) {
        return _empty(
          scheme,
          title: '还没有本地歌曲',
          message: '导入手机里的音频或 KTV 视频，点歌、收藏、队列都能用。',
          actionLabel: '导入本地歌曲',
          onAction: _importLocal,
        );
      }
      return _empty(
        scheme,
        title: _query.isEmpty ? '暂无歌曲' : '没搜到歌曲',
        message: _entries.isEmpty
            ? '还没有音乐源。可以先导入本地歌曲，或去站源管理安装音乐源。'
            : '换个歌名、歌手或音乐源再试试。',
        actionLabel: _entries.isEmpty ? '去站源管理' : '刷新',
        onAction: _entries.isEmpty
            ? () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const SourceManagementPage(),
                ),
              )
            : () => _loadBrowse(reset: true),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      itemCount: _tracks.length + (_hasMore ? 1 : 0),
      itemBuilder: (context, index) {
        if (index == _tracks.length) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: OutlinedButton(
              key: const ValueKey('music_load_more'),
              onPressed: _loadingMore ? null : _loadMore,
              child: Text(_loadingMore ? '加载中…' : '加载更多'),
            ),
          );
        }
        return _trackRow(scheme, _tracks[index]);
      },
    );
  }

  Widget _queueBody(ColorScheme scheme) {
    if (_library.queue.isEmpty) {
      return _empty(
        scheme,
        title: '已点队列是空的',
        message: '在点歌列表点加号，歌曲会排到这里。',
        actionLabel: '去点歌',
        onAction: () => setState(() => _section = _MusicSection.browse),
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
          child: Row(
            children: [
              Text(
                '共 ${_library.queue.length} 首',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              TextButton.icon(
                key: const ValueKey('music_queue_clear'),
                onPressed: () async {
                  setState(() => _library = _library.copyWith(queue: const []));
                  await _saveLibrary();
                },
                icon: const Icon(LucideIcons.trash, size: 17),
                label: const Text('清空'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            itemCount: _library.queue.length,
            itemBuilder: (context, index) {
              final track = _library.queue[index];
              return _trackRow(
                scheme,
                track,
                queueIndex: index,
                onPlay: () => _openTrack(track, queue: _library.queue),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _trackList(
    ColorScheme scheme,
    List<MusicTrack> tracks, {
    required String emptyTitle,
    required String emptyMessage,
  }) {
    if (tracks.isEmpty) {
      return _empty(scheme, title: emptyTitle, message: emptyMessage);
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      itemCount: tracks.length,
      itemBuilder: (context, index) => _trackRow(
        scheme,
        tracks[index],
        onPlay: () => _openTrack(tracks[index], queue: tracks),
      ),
    );
  }

  Widget _empty(
    ColorScheme scheme, {
    required String title,
    required String message,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(LucideIcons.disc_3, size: 48, color: scheme.primary),
            const SizedBox(height: 14),
            Text(
              title,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 16),
              FilledButton(onPressed: onAction, child: Text(actionLabel)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _cover(ColorScheme scheme, MusicTrack track) {
    final fallback = Container(
      width: 54,
      height: 54,
      decoration: BoxDecoration(
        color: scheme.primaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Icon(LucideIcons.disc_3, color: scheme.primary),
    );
    if (track.cover.isEmpty) return fallback;
    final resolved = resolveCoverUrl(
      track.cover,
      proxyBase: LocalMediaProxy.instance.baseUrl,
      extraHeaders: track.coverHeaders,
    );
    if (resolved.url.isEmpty) return fallback;
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: CachedNetworkImage(
        width: 54,
        height: 54,
        fit: BoxFit.cover,
        cacheManager: PosterCache.instance,
        imageUrl: resolved.url,
        httpHeaders: resolved.headers,
        placeholder: (_, _) => fallback,
        errorWidget: (_, _, _) => fallback,
      ),
    );
  }

  Widget _trackRow(
    ColorScheme scheme,
    MusicTrack track, {
    int? queueIndex,
    VoidCallback? onPlay,
  }) {
    final favorite = _library.isFavorite(track);
    final queued = _library.isQueued(track);
    final isCurrent = _player.isCurrent(track);
    return Card(
      color: isCurrent ? scheme.primaryContainer.withValues(alpha: 0.55) : null,
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Row(
          children: [
            if (queueIndex != null) ...[
              SizedBox(
                width: 28,
                child: Text(
                  '${queueIndex + 1}',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: scheme.primary,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              const SizedBox(width: 4),
            ],
            _cover(scheme, track),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    track.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    [
                      if (track.subtitle.isNotEmpty) track.subtitle,
                      track.sourceLabel,
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              key: ValueKey('music_favorite_${track.key}'),
              tooltip: favorite ? '取消收藏' : '收藏',
              onPressed: () => _toggleFavorite(track),
              icon: Icon(
                favorite ? LucideIcons.heart : LucideIcons.heart,
                color: favorite ? scheme.primary : null,
              ),
            ),
            if (queueIndex == null)
              IconButton(
                key: ValueKey('music_enqueue_${track.key}'),
                tooltip: queued ? '已在队列' : '点歌',
                onPressed: () => _enqueue(track),
                icon: Icon(
                  queued ? LucideIcons.check : LucideIcons.plus,
                  color: queued ? scheme.primary : null,
                ),
              )
            else ...[
              IconButton(
                key: ValueKey('music_queue_up_$queueIndex'),
                tooltip: '上移',
                onPressed: queueIndex == 0
                    ? null
                    : () async {
                        setState(
                          () => _library = _library.copyWith(
                            queue: moveMusicTrack(
                              _library.queue,
                              queueIndex,
                              -1,
                            ),
                          ),
                        );
                        await _saveLibrary();
                      },
                icon: const Icon(LucideIcons.chevron_up),
              ),
              IconButton(
                key: ValueKey('music_queue_remove_$queueIndex'),
                tooltip: '移出队列',
                onPressed: () async {
                  final queue = [..._library.queue]..removeAt(queueIndex);
                  setState(() => _library = _library.copyWith(queue: queue));
                  await _saveLibrary();
                },
                icon: const Icon(LucideIcons.x),
              ),
            ],
            FilledButton.tonalIcon(
              key: ValueKey('music_play_${track.key}'),
              onPressed: onPlay ?? () => _openTrack(track),
              icon: Icon(
                isCurrent && _player.playing
                    ? LucideIcons.audio_lines
                    : LucideIcons.play,
                size: 17,
              ),
              label: Text(isCurrent ? '播放中' : '播放'),
            ),
          ],
        ),
      ),
    );
  }
}
