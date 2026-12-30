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
import 'system_tts.dart';

/// 其他书源小说听书的音频供给：正文分段用自带在线朗读（Edge 音色）
/// 合成、拼成整章 mp3 文件，喂给原生听书播放器（AudioPage）队列。
///
/// 以前其他书源只能进「系统朗读」简陋页逐句念，容器系统引擎静默
/// 不出声、自带合成也只在那页里（2026-12-30 用户截图：其他书源
/// 系统朗读页没声音，要求与原生听书一样界面能播放）。整章合成后
/// 播放、进度、倍速、定时、目录、上下章、后台锁屏全走原生听书
/// 那一套，不再维护第二套朗读界面。
typedef NovelTtsSynthesize =
    Future<Uint8List> Function(String text, NovelNarrationStyle style);

Future<Uint8List> _edgeSynthesize(String text, NovelNarrationStyle style) {
  // 每段一个合成器实例：style/rate 是实例字段，并发共用会串音色。
  final synthesizer = EdgeTtsSynthesizer()..style = style;
  return synthesizer(text);
}

class NovelTtsAudio {
  NovelTtsAudio(
    this.book, {
    NovelTtsSynthesize? synthesizer,
    Future<Directory> Function()? directoryProvider,
  }) : _synthesizer = synthesizer ?? _edgeSynthesize,
       _directoryProvider = directoryProvider ?? _cacheDirectory;

  final SystemTtsBook book;
  final NovelTtsSynthesize _synthesizer;
  final Future<Directory> Function() _directoryProvider;

  final Map<String, Future<AudioSource>> _inflight = {};
  final Map<String, Duration> _durations = {};
  final Map<int, Future<String>> _texts = {};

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

  /// 边听边读字幕轨：正文切句按时长均摊（合成时长已知时用真值，
  /// 未合成时按字数估，播放器位置仍以真实音频为准）。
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

  Future<AudioSource> sourceFor(String itemId, {String? toneId}) {
    final index = indexOf(itemId);
    if (index < 0) {
      return Future.error(StateError('目录里没有这一章'));
    }
    final style = styleForTone(toneId);
    final key = _key(index, style);
    final pending = _inflight[key];
    if (pending != null) return pending;
    final future = _synthesizeChapter(index, style, key);
    _inflight[key] = future;
    future.then<void>(
      (_) {
        if (identical(_inflight[key], future)) _inflight.remove(key);
        // 预合成下一章：连播跨章不现场等合成（后台锁屏同理）。
        if (index + 1 < book.chapters.length) {
          unawaited(
            sourceFor(
              book.chapters[index + 1].itemId,
              toneId: style.id,
            ).catchError((Object _) => AudioSource(itemId: itemId, url: '')),
          );
        }
      },
      onError: (Object _) {
        if (identical(_inflight[key], future)) _inflight.remove(key);
      },
    );
    return future;
  }

  Future<AudioSource> _synthesizeChapter(
    int index,
    NovelNarrationStyle style,
    String key,
  ) async {
    final chapter = book.chapters[index];
    final text = await textFor(index);
    final dir = await _directoryProvider();
    final digest = sha256
        .convert(utf8.encode('$key|${text.length}|${text.hashCode}'))
        .toString()
        .substring(0, 24);
    final file = File('${dir.path}/$digest.mp3');
    if (await file.exists() && await file.length() > 0) {
      final duration = durationForBytes(await file.length());
      _durations[key] = duration;
      return AudioSource(
        itemId: chapter.itemId,
        url: 'file://${file.path}',
        toneId: style.id,
        duration: duration,
      );
    }
    final chunks = packChunks(text);
    final parts = List<Uint8List?>.filled(chunks.length, null);
    var next = 0;
    Future<void> worker() async {
      while (next < chunks.length) {
        final at = next++;
        final audio = await _synthesizer(chunks[at], style);
        if (audio.isEmpty) {
          throw StateError('自带朗读合成失败，请检查网络后重试');
        }
        parts[at] = audio;
      }
    }

    // 三路并发合成：整章十几段串行要等几十秒，并发压到听书页
    // 取流超时内；段序靠下标拼回，不串句。
    await Future.wait([
      for (var i = 0; i < 3 && i < chunks.length; i++) worker(),
    ]);
    final builder = BytesBuilder(copy: false);
    for (final part in parts) {
      builder.add(part!);
    }
    final bytes = builder.takeBytes();
    // 先写临时名再改名：合成中途被杀不留半截文件冒充整章缓存。
    final staging = File('${file.path}.part');
    await staging.writeAsBytes(bytes, flush: true);
    await staging.rename(file.path);
    final duration = durationForBytes(bytes.length);
    _durations[key] = duration;
    return AudioSource(
      itemId: chapter.itemId,
      url: 'file://${file.path}',
      toneId: style.id,
      duration: duration,
    );
  }

  /// 正文打包成合成段：逐句拼到约 500 字一段，单句超长按上限切。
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
