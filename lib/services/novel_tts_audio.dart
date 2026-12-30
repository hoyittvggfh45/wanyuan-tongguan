import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import '../models/audio_extra.dart';
import '../models/chapter_media.dart';
import 'audio_subtitle_synth.dart';
import 'builtin_tts.dart';
import 'chapter_text_formatter.dart';
import 'narration_sentence.dart';
import 'novel_multi_voice.dart';
import 'novel_tts_preferences.dart';
import 'offline_tts.dart';
import 'offline_voice_pack.dart';
import 'scene_ambience.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'system_tts.dart';

/// 其他书源小说听书的音频供给：正文分段用自带在线朗读（Edge 音色）
/// 合成，喂给原生听书播放器（AudioPage）队列。
///
/// 渐进播放（2026-12-30 用户截图补丁97「加载超时」不能播定根）：
/// 一是 Edge 握手 v1 token 被服务端 403 整路断掉（见
/// edge_tts_token.dart），每段合成重试把整章拖过取流超时；
/// 二是整章合成完才给播放器地址，长章必然等一分钟级。
/// 现改首段小切（约 140 字）合成好立刻回本机流地址出声，后续段
/// 三路并发后台续合成、按序流式喂播放器，整章拼完落缓存文件
/// 供重听/下载。首段音色失败自动换其他音色重试，全失败明说哪路。
typedef NovelTtsSynthesize =
    Future<Uint8List> Function(String text, NovelNarrationStyle style);

Future<Uint8List> _edgeSynthesize(String text, NovelNarrationStyle style) {
  // 每段一个合成器实例：style/rate 是实例字段，并发共用会串音色。
  final prefs = NovelTtsPreferences.current;
  final synthesizer = EdgeTtsSynthesizer()
    ..style = style
    ..userPitchPercent = prefs.pitchPercent
    ..userRateFactor = prefs.rateFactor;
  return synthesizer(text);
}

/// 一段待合成文本与其音色（多人模式旁白/男声/女声各用各的）。
typedef NovelTtsChunk = ({String text, NovelNarrationStyle style});

/// 章节合成缓存代次。补丁100 时 Edge 整路断、男声章节落百度
/// 单女声合成整章落缓存，缓存键与 101/102 相同，路线修好后
/// 仍播旧女声缓存——用户选云希男声听到的还是女声定根。
/// 代次进缓存键，旧缓存整批失效重合成；以后合成路线/音色
/// 语义再变必须再升代次。
const novelTtsCacheGeneration = 2;

class _ChapterJob {
  _ChapterJob(this.key, this.chunks, this.cacheFile, this.estimatedDuration);

  final String key;
  final List<NovelTtsChunk> chunks;
  final File cacheFile;
  final Duration estimatedDuration;

  /// 已按序拼好的音频字节（流式供出与落缓存共用一份）。
  final BytesBuilder buffer = BytesBuilder(copy: false);
  int bufferedBytes = 0;
  bool done = false;
  Object? error;
  NovelNarrationStyle? usedStyle;
  final List<Completer<void>> _waiters = [];

  void notify() {
    final waiters = [..._waiters];
    _waiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<void> waitChange() {
    final completer = Completer<void>();
    _waiters.add(completer);
    return completer.future;
  }
}

class NovelTtsAudio {
  NovelTtsAudio(
    this.book, {
    NovelTtsSynthesize? synthesizer,
    Future<Directory> Function()? directoryProvider,
    OfflineTts? offlineTts,
  }) : _synthesizer = synthesizer ?? _edgeSynthesize,
       _directoryProvider = directoryProvider ?? _cacheDirectory,
       _offlineTts = offlineTts ?? OfflineTts();

  final SystemTtsBook book;
  final NovelTtsSynthesize _synthesizer;
  final Future<Directory> Function() _directoryProvider;
  final OfflineTts _offlineTts;

  final Map<String, _ChapterJob> _jobs = {};
  final Map<String, Duration> _durations = {};
  final Map<int, Future<String>> _texts = {};

  static HttpServer? _server;
  static final Map<String, _ChapterJob> _servedJobs = {};

  static Future<Directory> _cacheDirectory() async {
    final temp = await getTemporaryDirectory();
    final dir = Directory('${temp.path}/novel_tts_cache');
    await dir.create(recursive: true);
    return dir;
  }

  static NovelNarrationStyle styleForTone(String? toneId) =>
      NovelNarrationStyle.fromId(toneId);

  int indexOf(String itemId) =>
      book.chapters.indexWhere((chapter) => chapter.itemId == itemId);

  /// 本章可朗读正文（替换规则后）。取不到明说，不合成空音频假装能播。
  Future<String> textFor(int index) {
    return _texts.putIfAbsent(index, () async {
      final chapter = book.chapters[index];
      final content = await book.loadDisplay(index);
      final text = content
          .bodyBlocks(chapter.title)
          .whereType<ChapterParagraph>()
          .map((p) => p.text.trim())
          .where((p) => p.isNotEmpty)
          .join('\n');
      if (text.trim().isEmpty) {
        throw StateError('本章没有取到可朗读的正文，换一章或换个书源再试');
      }
      return text;
    });
  }

  Future<ChapterContent> contentFor(String itemId) async {
    final index = indexOf(itemId);
    if (index < 0) throw StateError('目录里没有这一章');
    return (await book.loadDisplay(index)).content;
  }

  Future<String?> excerptFor(String itemId) async {
    final index = indexOf(itemId);
    if (index < 0) return null;
    try {
      final text = await textFor(index);
      final first = text.split('\n').first.trim();
      return first.length <= 80 ? first : '${first.substring(0, 80)}…';
    } catch (_) {
      return null;
    }
  }

  Future<SubtitleTrack> subtitleFor(String itemId, String toneId) async {
    final index = indexOf(itemId);
    if (index < 0) return SubtitleTrack.empty;
    final text = await textFor(index);
    final style = styleForTone(toneId);
    final duration =
        _durations[_key(index, style)] ?? estimateDuration(text.length);
    return SubtitleSynthesis.build(text: text, duration: duration);
  }

  static Duration estimateDuration(int chars) =>
      Duration(milliseconds: (chars / 4.5 * 1000).round());

  /// Edge 输出 48kbps mp3：按字节估时长只给字幕/起点折算用。
  static Duration durationForBytes(int bytes) =>
      Duration(milliseconds: (bytes * 8 / 48).round());

  String _key(int index, NovelNarrationStyle style) =>
      '${book.bookId}|${book.chapters[index].itemId}|${style.id}';

  Future<AudioSource> sourceFor(String itemId, {String? toneId}) async {
    final index = indexOf(itemId);
    if (index < 0) throw StateError('目录里没有这一章');
    // 离线音色：声音包已下载走本机合成（旁白说书男声），
    // 没下载明说去下载，不回落在线假装离线。
    final style = toneId == offlineTtsToneId
        ? NovelNarrationStyle.storytelling
        : styleForTone(toneId);
    if (toneId == offlineTtsToneId && !await OfflineVoicePack().ready()) {
      await _offlineTts.synthesizeUnavailable();
    }
    final prefs = await NovelTtsPreferences.load();
    // 旁白选择落盘：重开这本书沿用所选音色，不回旧默认女声。
    if (toneId != null && toneId != offlineTtsToneId) {
      unawaited(
        SharedPreferences.getInstance().then(
          (sp) => sp.setString('system_tts_style', style.id),
        ),
      );
    }
    final packReady = await OfflineVoicePack().ready();
    final characters = await NovelCharacterVoices.load(book.bookId);
    final rolesSignature =
        (characters.roles.entries.toList()
              ..sort((a, b) => a.key.compareTo(b.key)))
            .map((e) => '${e.key}:${e.value.name}')
            .join(',');
    final key =
        'gen$novelTtsCacheGeneration|${_key(index, style)}|'
        '${prefs.cacheSignature}|${packReady ? 'offline' : 'online'}|'
        '$rolesSignature';
    final chapter = book.chapters[index];
    final text = await textFor(index);
    // 场景音效逐句跟随正文（2026-12-30 用户真机视频令）：
    // 本章正文逐句判场景+拟声触发建时间线登记混音器，
    // 播到哪句切哪类环境声；预合成下一章只登记不激活。
    SceneAmbienceMixer.instance.registerTimeline(
      chapter.itemId,
      buildSceneTimeline(text),
    );
    final dir = await _directoryProvider();
    final digest = sha256
        .convert(utf8.encode('$key|${text.length}|${text.hashCode}'))
        .toString()
        .substring(0, 24);
    final file = File('${dir.path}/$digest.mp3');
    if (await file.exists() && await file.length() > 0) {
      final duration = durationForBytes(await file.length());
      _durations[key] = duration;
      _durations[_key(index, style)] = duration;
      return AudioSource(
        itemId: chapter.itemId,
        url: 'file://${file.path}',
        toneId: style.id,
        duration: duration,
      );
    }
    var job = _jobs[key];
    if (job == null || job.error != null) {
      final learned = <String, NovelVoiceRole>{};
      job = _ChapterJob(
        key,
        buildChunks(
          text,
          narration: style,
          prefs: prefs,
          knownSpeakers: characters.roles,
          onSpeakerLearned: (name, role) => learned[name] = role,
        ),
        file,
        estimateDuration(text.length),
      );
      _jobs[key] = job;
      if (learned.isNotEmpty) unawaited(characters.learn(learned));
      unawaited(_runJob(job, style, index));
    }
    // 只等首段：首段合成好立刻给流地址出声，不等整章。
    while (job.bufferedBytes == 0 && !job.done && job.error == null) {
      await job.waitChange();
    }
    if (job.bufferedBytes == 0) {
      throw StateError('在线朗读合成失败：${job.error ?? '首段没有合成出音频'}，请检查网络后重试');
    }
    final port = await _ensureServer();
    _servedJobs[digest] = job;
    return AudioSource(
      itemId: chapter.itemId,
      url: 'http://127.0.0.1:$port/tts/$digest.mp3',
      toneId: style.id,
      duration: job.estimatedDuration,
    );
  }

  Future<void> _runJob(
    _ChapterJob job,
    NovelNarrationStyle style,
    int index,
  ) async {
    try {
      final parts = List<Uint8List?>.filled(job.chunks.length, null);
      var next = 0;
      var appendAt = 0;
      void appendReady() {
        while (appendAt < parts.length && parts[appendAt] != null) {
          job.buffer.add(parts[appendAt]!);
          job.bufferedBytes += parts[appendAt]!.length;
          appendAt++;
        }
        job.notify();
      }

      Future<void> worker() async {
        while (next < job.chunks.length) {
          final at = next++;
          parts[at] = at == 0
              ? await _synthesizeFirst(job, job.chunks[at].style)
              : await _synthesizer(job.chunks[at].text, job.chunks[at].style);
          if (parts[at]!.isEmpty) {
            throw StateError('自带朗读合成失败，请检查网络后重试');
          }
          appendReady();
        }
      }

      // 三路并发：首段小切先出声，后续段在播放中续合成。
      await Future.wait([
        for (var i = 0; i < 3 && i < job.chunks.length; i++) worker(),
      ]);
      final bytes = job.buffer.takeBytes();
      job.buffer.add(bytes);
      final staging = File('${job.cacheFile.path}.part');
      await staging.writeAsBytes(bytes, flush: true);
      await staging.rename(job.cacheFile.path);
      _durations[job.key] = durationForBytes(bytes.length);
      _durations[_key(index, style)] = _durations[job.key]!;
      job.done = true;
      job.notify();
      // 预合成下一章：连播跨章不现场等合成（后台锁屏同理）。
      if (index + 1 < book.chapters.length) {
        unawaited(
          sourceFor(
            book.chapters[index + 1].itemId,
            toneId: style.id,
          ).catchError((Object _) => AudioSource(itemId: '', url: '')),
        );
      }
    } catch (e) {
      job.error = e;
      job.done = true;
      job.notify();
    }
  }

  /// 首段合成：所选音色失败自动换其他音色重试，全失败把每路
  /// 失败原因拼出来明说，不让用户对着「加载超时」猜。
  Future<Uint8List> _synthesizeFirst(
    _ChapterJob job,
    NovelNarrationStyle style,
  ) async {
    final order = style.fallbackOrder;
    final failures = <String>[];
    for (final candidate in order) {
      try {
        final audio = await _synthesizer(job.chunks.first.text, candidate);
        if (audio.isNotEmpty) {
          job.usedStyle = candidate;
          return audio;
        }
        failures.add('${candidate.label}回空音频');
      } catch (e) {
        failures.add('${candidate.label}失败（$e）');
      }
    }
    throw StateError('在线朗读音色都合成失败：${failures.join('；')}');
  }

  static Future<int> _ensureServer() async {
    final existing = _server;
    if (existing != null) return existing.port;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen((request) async {
      try {
        await _serve(request);
      } catch (_) {
        try {
          request.response.statusCode = HttpStatus.internalServerError;
          await request.response.close();
        } catch (_) {}
      }
    });
    return server.port;
  }

  /// 流式供出已合成字节：播放器先播首段，后续段合成到哪喂到哪；
  /// Range 起点还没合成到就等合成推进，不回 416 把播放器打死。
  static Future<void> _serve(HttpRequest request) async {
    final match = RegExp(
      r'^/tts/([0-9a-f]+)\.mp3$',
    ).firstMatch(request.uri.path);
    final job = match == null ? null : _servedJobs[match.group(1)];
    final response = request.response;
    if (job == null) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    var start = 0;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    if (range != null) {
      final parsed = RegExp(r'bytes=(\d+)-').firstMatch(range);
      if (parsed != null) start = int.parse(parsed.group(1)!);
    }
    while (job.bufferedBytes <= start && !job.done) {
      await job.waitChange();
    }
    if (start > 0 && start >= job.bufferedBytes) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */${job.bufferedBytes}',
      );
      await response.close();
      return;
    }
    response.bufferOutput = false;
    response.headers.contentType = ContentType('audio', 'mpeg');
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (start > 0) {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${job.done ? job.bufferedBytes - 1 : ''}/'
        '${job.done ? job.bufferedBytes : '*'}',
      );
    }
    var sent = start;
    while (true) {
      if (sent < job.bufferedBytes) {
        final bytes = job.buffer.toBytes();
        response.add(bytes.sublist(sent, job.bufferedBytes));
        sent = job.bufferedBytes;
        await response.flush();
        continue;
      }
      if (job.done) break;
      await job.waitChange();
    }
    await response.close();
  }

  /// 整章切段：多人模式按旁白/男声/女声分角色切，单音色模式
  /// 整章一个音色。首段都压到约 140 字先出声，后续约 420 字一段。
  /// 旁白与对话音色撞了（旁白选了男声音色）时对话换同性别另一
  /// 自然音色，保证听得出是两个人。
  static List<NovelTtsChunk> buildChunks(
    String text, {
    required NovelNarrationStyle narration,
    required NovelTtsPreferences prefs,
    Map<String, NovelVoiceRole> knownSpeakers = const {},
    void Function(String name, NovelVoiceRole role)? onSpeakerLearned,
  }) {
    if (!prefs.multiVoice) {
      return [
        for (final chunk in packProgressiveChunks(text))
          (text: chunk, style: narration),
      ];
    }
    NovelNarrationStyle distinct(
      NovelNarrationStyle want,
      NovelNarrationStyle alternate,
    ) => want == narration ? alternate : want;
    final male = distinct(prefs.maleStyle, NovelNarrationStyle.yunjian);
    final female = distinct(prefs.femaleStyle, NovelNarrationStyle.xiaoyi);
    final chunks = <NovelTtsChunk>[];
    for (final segment in splitMultiVoiceSegments(
      text,
      knownSpeakers: knownSpeakers,
      // 无线索对话归旁白同性别延续，不一句男一句女。
      fallbackRole: narration.isMale
          ? NovelVoiceRole.male
          : NovelVoiceRole.female,
      onSpeakerLearned: onSpeakerLearned,
    )) {
      final style = switch (segment.role) {
        NovelVoiceRole.narration => narration,
        NovelVoiceRole.male => male,
        NovelVoiceRole.female => female,
      };
      final cap = chunks.isEmpty ? 70 : 300;
      for (final piece in packChunks(segment.text, maxChars: cap)) {
        chunks.add((text: piece, style: style));
      }
    }
    if (chunks.isEmpty) {
      return [
        for (final chunk in packProgressiveChunks(text))
          (text: chunk, style: narration),
      ];
    }
    return chunks;
  }

  /// 渐进分段：首段约 70 字先出声（离线合成慢也等得起），
  /// 其余约 300 字一段续合成。
  static List<String> packProgressiveChunks(String text) {
    final first = packChunks(text, maxChars: 70);
    if (first.length <= 1) return first;
    final restText = first.skip(1).join();
    return [first.first, ...packChunks(restText, maxChars: 300)];
  }

  /// 正文打包成合成段：逐句拼到约 [maxChars] 字一段，单句超长按上限切。
  static List<String> packChunks(String text, {int maxChars = 500}) {
    final chunks = <String>[];
    var current = StringBuffer();
    var cursor = 0;
    while (true) {
      final range = nextSentenceRange(text, cursor, maxLength: maxChars);
      if (range == null) break;
      cursor = range.end;
      final sentence = text.substring(range.start, range.end).trim();
      if (sentence.isEmpty) continue;
      if (current.isNotEmpty && current.length + sentence.length > maxChars) {
        chunks.add(current.toString());
        current = StringBuffer();
      }
      current.write(sentence);
    }
    if (current.isNotEmpty) chunks.add(current.toString());
    return chunks;
  }
}
