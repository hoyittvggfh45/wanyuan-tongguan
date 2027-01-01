/// Audio-side extras for the listening page: voice tones (智能朗读 / 真人讲书),
/// the spoken-subtitle track (边听边读), and related works (原著小说 / 改编短剧).
///
/// Shapes verified against live responses and against the official client's
/// own models. Two details matter and are easy to get wrong:
///
///  * `/api/v1/books/{id}/tones` uses **lowercase** JSON keys (`id`, `title`,
///    `description`, `badge`, `is_multi_tone`), unlike the PascalCase
///    `ToneInfo` RPC model.
///  * `/api/v1/chapters/{id}/timeline` only answers when `genre` and `tone_id`
///    are supplied explicitly; the backend defaults (`genre=4`, `tone_id=99`)
///    return `1301008 no available speech text`.
library;

/// A selectable reading voice.
class AudioTone {
  const AudioTone({
    required this.id,
    required this.title,
    this.description = '',
    this.badge = '',
    this.iconUrl = '',
    this.isMultiTone = false,
    this.gender = 0,
  });

  final String id;
  final String title;

  /// Short quality caption, e.g. `自然流畅` / `超自然` / `声临其境`.
  final String description;

  /// Corner chip such as `升级`; empty for most tones.
  final String badge;
  final String iconUrl;

  /// Multi-role dialogue tones (多角色对话), shown in their own group.
  final bool isMultiTone;

  /// `1` male-leaning, `2` female-leaning, `0` unspecified.
  final int gender;

  bool get isEmpty => id.isEmpty && title.isEmpty;

  static AudioTone? fromRaw(dynamic raw) {
    if (raw is! Map) return null;
    final id = _string(raw['id']);
    final title = _string(raw['title']);
    if (id.isEmpty && title.isEmpty) return null;
    return AudioTone(
      id: id,
      title: title,
      description: _string(raw['description']),
      badge: _string(raw['badge']),
      iconUrl: _string(raw['icon_url']),
      isMultiTone: raw['is_multi_tone'] == true,
      gender: _int(raw['tone_gender']),
    );
  }
}

/// Every voice the backend offers for one book.
class AudioToneSet {
  const AudioToneSet({
    this.ttsTones = const [],
    this.offlineTones = const [],
    this.narratorTones = const [],
    this.genreType = 0,
    this.relatedNovel,
  });

  /// 智能朗读 voices (the 多角色对话 / 成熟大叔音 family).
  final List<AudioTone> ttsTones;

  /// Downloaded/offline voices.
  final List<AudioTone> offlineTones;

  /// 真人讲书 narrators, whose `title` is already `主播：…`.
  final List<AudioTone> narratorTones;

  /// `req_book_genre_type` from the tones endpoint.
  ///
  /// `1` marks an audio book (有声书 / 有声剧): its playinfo answer ignores
  /// `tone_id` and always returns the same recording when requested with that
  /// book's own chapter IDs. Verified against 7 books — `genre_type == 1`
  /// always coincided with `tone_id=0` being playable and with all voices
  /// resolving to one TOS object id, while `0` always meant one distinct
  /// stream per voice.
  final int genreType;

  /// Whether this book's chapters serve a fixed recording. TTS choices may
  /// still be available through [relatedNovel], with that novel's chapters.
  bool get hasFixedTone => genreType == 1;

  /// The exact ebook identity used by the intelligent-reading voices.
  ///
  /// Note: A fixed recording can have TTS versions under another book ID — see
  /// .agents/notes/implemented/bug-fix/2026-09-16-linked-audio-voices.md.
  final RelatedWork? relatedNovel;

  bool get isEmpty =>
      ttsTones.isEmpty && offlineTones.isEmpty && narratorTones.isEmpty;

  /// First tone to preselect, preferring a multi-role tone as the official page
  /// does, then the first available voice.
  AudioTone? get recommended {
    for (final tone in ttsTones) {
      if (tone.isMultiTone) return tone;
    }
    if (ttsTones.isNotEmpty) return ttsTones.first;
    if (narratorTones.isNotEmpty) return narratorTones.first;
    return null;
  }

  static AudioToneSet fromPayload(Map<String, dynamic> payload) {
    final data = _resolveData(payload);
    if (data == null) return const AudioToneSet();
    return AudioToneSet(
      ttsTones: _toneList(data['tts_tones']),
      offlineTones: _toneList(data['offline_tts_tones']),
      narratorTones: _narratorTones(data),
      genreType: _int(data['req_book_genre_type']),
      relatedNovel: _relatedNovel(data),
    );
  }
}

RelatedWork? _relatedNovel(Map<String, dynamic> data) {
  final books = data['book_infos'];
  final entries = books is List ? books.whereType<Map>().toList() : <Map>[];
  final raw = data['relate_novel_bookid'];
  var id =
      _decimalBookId(data['relate_novel_bookid_str']) ?? _decimalBookId(raw);
  if (id == null && raw is num && raw.isFinite && raw > 0) {
    // The Go JSON bridge can round int64 IDs. Only an unambiguous ebook in
    // the same numeric bucket can restore an exact identity from book_infos.
    final candidates = <String>{};
    for (final entry in entries) {
      final candidate = _decimalBookId(entry['book_id']);
      if (_string(entry['is_ebook']) == '1' &&
          candidate != null &&
          double.tryParse(candidate) == raw.toDouble()) {
        candidates.add(candidate);
      }
    }
    if (candidates.length == 1) {
      id = candidates.single;
    } else if (candidates.isEmpty &&
        raw <= 9007199254740992 &&
        raw == raw.truncateToDouble()) {
      id = raw.toInt().toString();
    }
  }
  if (id == null) return null;
  for (final entry in entries) {
    if (_string(entry['book_id']) == id) {
      return RelatedWork._work(entry, kind: 'book', label: '原著小说');
    }
  }
  return RelatedWork(kind: 'book', id: id, title: '', label: '原著小说');
}

String? _decimalBookId(dynamic raw) {
  if (raw is! String) return null;
  final value = raw.trim();
  return RegExp(r'^[1-9][0-9]*$').hasMatch(value) ? value : null;
}

/// One spoken subtitle line with its start offset.
class SubtitleCue {
  const SubtitleCue({required this.startMs, required this.text});

  final int startMs;
  final String text;
}

/// The 边听边读 timeline.
///
/// Note: 字幕端点必须显式传 genre/tone_id，默认参数恒返回 1301008 — 见
/// .agents/notes/implemented/feature/2026-09-10-detail-audio-replica.md
///
/// The backend returns `data.speech_text` as plain lines of the form
/// `[3025,0]<3025,0,0>对不起`; only the leading offset and the trailing text are
/// meaningful here.
class SubtitleTrack {
  const SubtitleTrack(this.cues);

  static const empty = SubtitleTrack([]);

  final List<SubtitleCue> cues;

  /// 第 [index] 句朗读结束的时刻（毫秒）。
  ///
  /// 字幕只存每句的起点，结束时间就是下一句的开始时间——听书是连续朗读，
  /// 两句之间没有留白。最后一句没有后继，按 [fallbackMs] 估一个，
  /// 免得「等这句读完」的判据永远不成立。
  int endMsAt(int index, {int fallbackMs = 6000}) {
    if (index < 0 || index >= cues.length) return -1;
    if (index + 1 < cues.length) return cues[index + 1].startMs;
    return cues[index].startMs + fallbackMs;
  }

  bool get isEmpty => cues.isEmpty;
  bool get isNotEmpty => cues.isNotEmpty;

  /// Index of the line that should be highlighted at [position], or `-1`.
  /// Cues are sorted by start time, so this is a binary search.
  int indexAt(Duration position) {
    if (cues.isEmpty) return -1;
    final target = position.inMilliseconds;
    if (target < cues.first.startMs) return -1;
    var low = 0;
    var high = cues.length - 1;
    var found = -1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      if (cues[mid].startMs <= target) {
        found = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return found;
  }

  SubtitleCue? cueAt(Duration position) {
    final index = indexAt(position);
    return index < 0 ? null : cues[index];
  }

  /// The current line and the one that follows, matching the two-line display.
  (SubtitleCue? current, SubtitleCue? next) windowAt(Duration position) {
    final index = indexAt(position);
    if (index < 0) return (null, cues.isEmpty ? null : cues.first);
    return (cues[index], index + 1 < cues.length ? cues[index + 1] : null);
  }

  static SubtitleTrack parse(dynamic speechText) {
    final raw = _string(speechText);
    if (raw.isEmpty) return empty;
    final cues = <SubtitleCue>[];
    for (final line in raw.split('\n')) {
      final match = _cuePattern.firstMatch(line.trim());
      if (match == null) continue;
      final startMs = int.tryParse(match.group(1) ?? '');
      final text = (match.group(2) ?? '').trim();
      if (startMs == null || text.isEmpty) continue;
      cues.add(SubtitleCue(startMs: startMs, text: text));
    }
    if (cues.isEmpty) return empty;
    cues.sort((a, b) => a.startMs.compareTo(b.startMs));
    return SubtitleTrack(List.unmodifiable(cues));
  }

  static SubtitleTrack fromPayload(Map<String, dynamic> payload) {
    final data = _resolveData(payload);
    if (data == null) return empty;
    return parse(data['speech_text']);
  }

  /// `[3025,0]<3025,0,0>对不起`
  static final _cuePattern = RegExp(r'^\[(\d+),\d+\]<\d+,\d+,\d+>(.*)$');
}

/// A companion work shown next to the audio player: the original novel or an
/// adaptation. Derives from `/api/v1/books/{id}/related`.
class RelatedWork {
  const RelatedWork({
    required this.kind,
    required this.id,
    required this.title,
    this.cover = '',
    this.label = '',
  });

  /// `book` for the original novel, `video` for a short-drama adaptation.
  final String kind;
  final String id;
  final String title;
  final String cover;

  /// Caption under the title (`原著小说` / `改编短剧`).
  final String label;

  bool get isEmpty => id.isEmpty && title.isEmpty;

  static List<RelatedWork> fromPayload(Map<String, dynamic> payload) {
    final data = _resolveData(payload);
    if (data == null) return const [];
    final cells = data['cell_data'];
    if (cells is! List) return const [];
    final works = <RelatedWork>[];
    for (final cell in cells) {
      if (cell is! Map) continue;
      final books = cell['book_data'];
      if (books is List) {
        for (final entry in books) {
          final work = _work(entry, kind: 'book', label: '原著小说');
          if (work != null) works.add(work);
        }
      }
      final videos = cell['video_data'];
      if (videos is List) {
        for (final entry in videos) {
          final work = _work(entry, kind: 'video', label: '改编短剧');
          if (work != null) works.add(work);
        }
      }
      if (works.isNotEmpty) break;
    }
    return List.unmodifiable(works);
  }

  static RelatedWork? _work(
    dynamic raw, {
    required String kind,
    required String label,
  }) {
    if (raw is! Map) return null;
    final title = _string(raw['book_name']).isNotEmpty
        ? _string(raw['book_name'])
        : _string(raw['title']);
    // Series entries identify themselves with `series_id`; episode results keep
    // `book_id`, so accept both.
    final id = _string(raw['book_id']).isNotEmpty
        ? _string(raw['book_id'])
        : _string(raw['series_id']);
    if (id.isEmpty && title.isEmpty) return null;
    final cover = _string(raw['thumb_url']).isNotEmpty
        ? _string(raw['thumb_url'])
        : _string(raw['cover']).isNotEmpty
        ? _string(raw['cover'])
        : _string(raw['cover_url']).isNotEmpty
        ? _string(raw['cover_url'])
        : _string(raw['poster_url']);
    return RelatedWork(
      kind: kind,
      id: id,
      title: title,
      cover: cover,
      label: label,
    );
  }
}

/// 真人讲书 narrators identify themselves with `abook_id`, a large int64 the
/// upstream JSON serialises as a number and therefore rounds. Recover the
/// exact value from `book_infos` whenever possible.
///
/// 2026-12-24 用户两次报听书真人讲书没有了（01:28、10:38，补丁68 放宽
/// 名字闸门后真机仍没有）：旧口径只要精确 id 恢复不出来就整条丢弃，
/// 入口随之消失——而恢复不出来的情形不止名字对不上：小说侧请求时
/// `book_infos` 可能只有有声版一行却不在同一舍入桶、多个有声版同桶
/// 消歧失败、`audio_tones` 干脆为空只剩 `book_infos` 里的有声版行、
/// id 字段换成 `book_id` 数字、book_infos 的 book_id 是数字不是字符串。
/// 新口径：真人条目永不因恢复失败消失。依次用精确字符串 id、舍入桶
/// 匹配（名字包含匹配）、book_infos 唯一有声版、名字唯一匹配、同数
/// 按序对应恢复；全都对不上时保留舍入 id 本身（点开失败有提示，也比
/// 入口凭空消失强）；`audio_tones` 为空时直接用 book_infos 的有声版
/// 行合成真人条目。
List<AudioTone> _narratorTones(Map<String, dynamic> data) {
  final exact = _exactBookIds(data['book_infos']);
  // 有声版候选：明确有声书行，或没标 ebook 的行（原著 ebook 行排除）。
  final candidates = exact.where((book) => !book.isEbook).toList();
  final raw =
      data['audio_tones'] ?? data['narrator_tones'] ?? data['audio_tone_list'];
  final entries = raw is List ? raw.whereType<Map>().toList() : const <Map>[];
  final tones = <AudioTone>[];
  final seen = <String>{};
  void addTone(String id, String title, Map? entry) {
    if (id.isEmpty || !seen.add(id)) return;
    final patched = <String, dynamic>{
      if (entry != null) ...Map<String, dynamic>.from(entry),
      'id': id,
      'title': title.isNotEmpty ? title : '真人讲书',
    };
    final tone = AudioTone.fromRaw(patched);
    if (tone != null) tones.add(tone);
  }

  for (var i = 0; i < entries.length; i++) {
    final entry = entries[i];
    final title = _narratorTitle(entry);
    final id = _narratorId(entry, title, candidates, i, entries.length);
    if (id != null) addTone(id, title, entry);
  }
  if (tones.isEmpty && candidates.isNotEmpty) {
    // audio_tones 为空/全对不上：book_infos 里的有声版行就是真人版本，
    // 直接合成条目，入口不能因为上游少给一个字段就消失。
    for (final book in candidates) {
      addTone(
        book.id,
        book.author.isNotEmpty ? '主播：${book.author}' : '真人讲书',
        null,
      );
    }
  }
  return List.unmodifiable(tones);
}

String _narratorTitle(Map entry) {
  for (final key in ['title', 'name', 'narrator', 'anchor', 'author']) {
    final value = _string(entry[key]);
    if (value.isEmpty) continue;
    return value.startsWith('主播') ? value : '主播：$value';
  }
  return '真人讲书';
}

String? _narratorId(
  Map entry,
  String title,
  List<_ExactBook> candidates,
  int index,
  int entryCount,
) {
  for (final key in [
    'abook_id_str',
    'book_id_str',
    'id_str',
    'book_id',
    'abook_id',
    'id',
  ]) {
    final value = entry[key];
    // Exact ids arrive as decimal strings. A bare numeric `id` is a tone id,
    // not a book id, so only long decimal strings count here.
    if (value is String && RegExp(r'^[1-9][0-9]{9,}$').hasMatch(value.trim())) {
      return value.trim();
    }
  }
  num? numeric;
  for (final key in ['abook_id', 'book_id', 'id']) {
    final value = entry[key];
    // 长数字才是书 id；小数字是音色 id，不能当真人版本打开。
    if (value is num && value.isFinite && value.abs() >= 1000000000000) {
      numeric = value;
      break;
    }
  }
  if (numeric == null) {
    // 条目没带可用 id：靠名字/唯一候选/同数按序从 book_infos 认领。
    return _matchCandidateByName(title, candidates) ??
        (candidates.length == 1 ? candidates.single.id : null) ??
        (candidates.length == entryCount && index < candidates.length
            ? candidates[index].id
            : null);
  }
  final rounded = numeric.toDouble();
  // A double keeps every integer up to 2^53 exactly; below that the numeric
  // id is already exact and needs no recovery.
  if (rounded.abs() <= 9007199254740992) {
    return numeric is int ? '$numeric' : rounded.toStringAsFixed(0);
  }
  return _matchExactBookId(rounded, title, candidates) ??
      _matchCandidateByName(title, candidates) ??
      (candidates.length == 1 ? candidates.single.id : null) ??
      (candidates.length == entryCount && index < candidates.length
          ? candidates[index].id
          : null) ??
      // 全对不上也保留条目：舍入 id 点开可能失败并有提示，但真人入口
      // 不能再凭空消失（2026-12-24 用户两次报没有真人讲书）。
      (numeric is int ? '$numeric' : rounded.toStringAsFixed(0));
}

String? _matchExactBookId(
  double rounded,
  String title,
  List<_ExactBook> candidates,
) {
  // Only a book whose exact string rounds back to the same double can be the
  // value the upstream rounded away.
  final bucket = <_ExactBook>[
    for (final book in candidates)
      if (double.tryParse(book.id) case final parsed?)
        if (parsed == rounded) book,
  ];
  if (bucket.isEmpty) return null;
  final byName = _matchCandidateByName(title, bucket);
  if (byName != null) return byName;
  final audioIds = bucket
      .where((book) => book.isAudioBook)
      .map((book) => book.id)
      .toSet();
  if (audioIds.length == 1) return audioIds.single;
  // 同桶多个有声版消歧失败：任一都是这本书的真人版本，取第一个精确
  // id，也比保留舍入 id 或整条丢弃强。
  if (audioIds.length > 1) {
    return bucket.firstWhere((book) => book.isAudioBook).id;
  }
  final allIds = bucket.map((book) => book.id).toSet();
  if (allIds.length == 1) return allIds.single;
  return bucket.first.id;
}

/// 名字唯一匹配：归一后相等或互为包含（author 常带原著作者/平台后缀，
/// 主播名也可能只是 author 的一部分），多主播按名字集合比。
String? _matchCandidateByName(String title, List<_ExactBook> candidates) {
  final wanted = _normalizeNarratorName(title);
  if (wanted.isEmpty) return null;
  final matches = <String>{};
  for (final book in candidates) {
    final author = _normalizeNarratorName(book.author);
    if (author.isEmpty) continue;
    if (author == wanted ||
        author.contains(wanted) ||
        wanted.contains(author)) {
      matches.add(book.id);
    }
  }
  return matches.length == 1 ? matches.single : null;
}

List<_ExactBook> _exactBookIds(dynamic raw) {
  if (raw is! List) return const [];
  final books = <_ExactBook>[];
  final seen = <String>{};
  for (final entry in raw) {
    if (entry is! Map) continue;
    var id = '';
    for (final key in [
      'book_id_str',
      'abook_id_str',
      'id_str',
      'book_id',
      'abook_id',
      'id',
    ]) {
      final value = entry[key];
      if (value is String && value.trim().isNotEmpty) {
        id = value.trim();
        break;
      }
      // book_id 也可能是数字（Dart int64 内精确，舍入过也仍在同一桶）。
      if (value is num && value.isFinite && value.abs() >= 1000000000000) {
        id = value is int ? '$value' : value.toDouble().toStringAsFixed(0);
        break;
      }
    }
    if (id.isEmpty || !seen.add(id)) continue;
    final isEbook =
        _string(entry['is_ebook']) == '1' || entry['is_ebook'] == true;
    books.add(
      _ExactBook(
        id: id,
        author: [
          _string(entry['author']),
          _string(entry['author_name']),
          _string(entry['narrator']),
          _string(entry['anchor']),
        ].firstWhere((value) => value.isNotEmpty, orElse: () => ''),
        // book_type=1 是有声书；is_ebook=0 的行同样不是原著文本行。
        isAudioBook:
            _isAudioBookType(entry['book_type']) ||
            _string(entry['is_ebook']) == '0' ||
            entry['is_ebook'] == false,
        isEbook: isEbook,
      ),
    );
  }
  return List.unmodifiable(books);
}

bool _isAudioBookType(Object? value) => value == 1 || value == '1';

/// 主播名归一：去「主播/演播/播讲」前缀与一切分隔标点，多主播按名字
/// 集合排序——「主播：甲；乙」与 author「乙、甲」视为同一组人。
String _normalizeNarratorName(String value) {
  final stripped = value.replaceFirst(RegExp(r'^\s*(主播|演播|播讲|朗读)[:：]\s*'), '');
  final parts =
      stripped
          .split(RegExp(r'[；;、,，/／|｜·・\s]+'))
          .map((part) => part.replaceAll(RegExp(r'[\[\]（）()《》<>]'), ''))
          .where((part) => part.isNotEmpty)
          .toList()
        ..sort();
  return parts.join();
}

class _ExactBook {
  const _ExactBook({
    required this.id,
    required this.author,
    required this.isAudioBook,
    this.isEbook = false,
  });

  final String id;
  final String author;
  final bool isAudioBook;
  final bool isEbook;
}

List<AudioTone> _toneList(dynamic raw, {String idKey = 'id'}) {
  if (raw is! List) return const [];
  final tones = <AudioTone>[];
  for (final entry in raw) {
    if (entry is Map && idKey != 'id' && entry['id'] == null) {
      final patched = Map<String, dynamic>.from(entry);
      patched['id'] = patched[idKey];
      final tone = AudioTone.fromRaw(patched);
      if (tone != null) tones.add(tone);
      continue;
    }
    final tone = AudioTone.fromRaw(entry);
    if (tone != null) tones.add(tone);
  }
  return List.unmodifiable(tones);
}

Map<String, dynamic>? _resolveData(Map<String, dynamic> payload) {
  dynamic data = payload['data'] ?? payload;
  if (data is Map && data['data'] is Map) data = data['data'];
  if (data is! Map) return null;
  return Map<String, dynamic>.from(data);
}

String _string(dynamic value) => value == null ? '' : '$value'.trim();

int _int(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.isFinite ? value.toInt() : 0;
  if (value is String) return int.tryParse(value.trim()) ?? 0;
  return 0;
}
