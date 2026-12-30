import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:ffi/ffi.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'builtin_tts.dart';

/// 离线声音包（2026-12-30 用户令「各种声音能不能离线下载好
/// 内置进去」）：sherpa-onnx 引擎 arm64 .so + Kokoro 多说话人
/// 中文模型包下载到应用存储，Dart FFI 按绝对路径动态加载
/// （不塞热补丁原生预加载，避开加载失败整包回滚拉黑），
/// 断网合成男女多声。引擎/模型版本钉死 v2.0.4 / Kokoro
/// int8 multi-lang v1.1，结构体布局照该版 c-api.h。
const offlineEngineVersion = 'v2.0.4';
const offlineEngineUrl =
    'https://github.com/k2-fsa/sherpa-onnx/releases/download/'
    '$offlineEngineVersion/sherpa-onnx-$offlineEngineVersion-android.tar.bz2';
const offlineEngineBytes = 53205675;
const offlineModelName = 'kokoro-int8-multi-lang-v1_1';
const offlineModelUrl =
    'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/'
    '$offlineModelName.tar.bz2';
const offlineModelBytes = 147082503;

/// Kokoro v1.1 说话人共 103 人：中文女声 sid 3-57（55 人）、
/// 中文男声 sid 58-102（45 人），照 sherpa-onnx 官方映射表。
/// 在线音色目录映射到精选 sid，换音色离线也真换声、男女不串。
const offlineSpeakerIds = <String, int>{
  'standard': 3,
  'xiaoyi': 12,
  'xiaobei': 28,
  'xiaoni': 44,
  'lifelike': 58,
  'yunjian': 72,
  'storytelling': 88,
  'yunxia': 102,
};

int offlineSpeakerIdFor(NovelNarrationStyle style) =>
    offlineSpeakerIds[style.id] ??
    (style.isMale
        ? offlineSpeakerIds['lifelike']!
        : offlineSpeakerIds['standard']!);

class OfflineVoicePack {
  OfflineVoicePack({Future<Directory> Function()? directoryProvider})
    : _directoryProvider = directoryProvider ?? _defaultDirectory;

  final Future<Directory> Function() _directoryProvider;

  static Future<Directory> _defaultDirectory() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/offline_voice_pack');
    await dir.create(recursive: true);
    return dir;
  }

  Future<Directory> engineDir() async =>
      Directory('${(await _directoryProvider()).path}/engine');
  Future<Directory> modelDir() async =>
      Directory('${(await _directoryProvider()).path}/$offlineModelName');

  Future<File?> _findFile(Directory dir, String name) async {
    if (!await dir.exists()) return null;
    await for (final entry in dir.list(recursive: true)) {
      if (entry is File && entry.path.endsWith('/$name')) return entry;
    }
    return null;
  }

  /// 引擎 .so（arm64）：c-api 与 onnxruntime 都在才算齐。
  Future<({File cApi, File onnx})?> engineFiles() async {
    final dir = await engineDir();
    final cApi = await _findFile(dir, 'libsherpa-onnx-c-api.so');
    final onnx = await _findFile(dir, 'libonnxruntime.so');
    if (cApi == null || onnx == null) return null;
    if (!cApi.path.contains('arm64')) return null;
    return (cApi: cApi, onnx: onnx);
  }

  Future<bool> engineReady() async => await engineFiles() != null;

  Future<bool> modelReady() async {
    final dir = await modelDir();
    final model = await _findFile(dir, 'model.int8.onnx');
    final voices = await _findFile(dir, 'voices.bin');
    final tokens = await _findFile(dir, 'tokens.txt');
    return model != null && voices != null && tokens != null;
  }

  Future<bool> ready() async => await engineReady() && await modelReady();

  Future<int> downloadedBytes() async {
    final base = await _directoryProvider();
    var total = 0;
    if (!await base.exists()) return 0;
    await for (final entry in base.list(recursive: true)) {
      if (entry is File) total += await entry.length();
    }
    return total;
  }

  Future<void> _download(
    String url,
    int expectedBytes,
    File archiveFile,
    void Function(double progress)? onProgress,
  ) async {
    final client = http.Client();
    try {
      final response = await client.send(http.Request('GET', Uri.parse(url)));
      if (response.statusCode != 200) {
        throw StateError('下载失败（HTTP ${response.statusCode}）');
      }
      final total = response.contentLength ?? expectedBytes;
      var received = 0;
      final sink = archiveFile.openWrite();
      try {
        await for (final chunk in response.stream) {
          sink.add(chunk);
          received += chunk.length;
          if (total > 0) onProgress?.call(received / total * 0.9);
        }
      } finally {
        await sink.close();
      }
      if (received != expectedBytes) {
        throw StateError('下载不完整（$received/$expectedBytes 字节），重试');
      }
    } finally {
      client.close();
    }
  }

  Future<void> _extract(
    File archiveFile,
    Directory target, {
    bool Function(String path)? keep,
  }) async {
    final bytes = await archiveFile.readAsBytes();
    final tar = BZip2Decoder().decodeBytes(bytes);
    final archive = TarDecoder().decodeBytes(tar);
    for (final entry in archive) {
      if (!entry.isFile) continue;
      if (keep != null && !keep(entry.name)) continue;
      final out = File('${target.path}/${entry.name}');
      await out.parent.create(recursive: true);
      await out.writeAsBytes(entry.content as List<int>, flush: true);
    }
  }

  /// 下载引擎+模型（约 200MB）并解包。引擎包只留 arm64-v8a
  /// 的 .so，其余 ABI 不落盘占空间。
  Future<void> download({void Function(double progress)? onProgress}) async {
    final base = await _directoryProvider();
    await base.create(recursive: true);
    if (!await engineReady()) {
      final archiveFile = File('${base.path}/engine.tar.bz2');
      await _download(
        offlineEngineUrl,
        offlineEngineBytes,
        archiveFile,
        (p) => onProgress?.call(p * 0.27),
      );
      await _extract(
        archiveFile,
        await engineDir(),
        keep: (path) => path.contains('arm64-v8a') && path.endsWith('.so'),
      );
      await archiveFile.delete();
      if (!await engineReady()) {
        throw StateError('引擎包解包后没找到 arm64 .so');
      }
    }
    if (!await modelReady()) {
      final archiveFile = File('${base.path}/model.tar.bz2');
      await _download(
        offlineModelUrl,
        offlineModelBytes,
        archiveFile,
        (p) => onProgress?.call(0.27 + p * 0.73),
      );
      await _extract(archiveFile, base);
      await archiveFile.delete();
      if (!await modelReady()) {
        throw StateError('模型包解包后文件不齐');
      }
    }
    onProgress?.call(1);
  }

  Future<void> delete() async {
    final base = await _directoryProvider();
    if (await base.exists()) await base.delete(recursive: true);
    _OfflineSynthesizer.reset();
  }

  /// 离线合成一句/一段，返回 wav 字节。引擎在 isolate 里跑，
  /// 不卡界面；同一 isolate 内复用已加载模型。
  Future<Uint8List> synthesize(
    String text,
    NovelNarrationStyle style, {
    double speed = 1,
  }) async {
    final engine = await engineFiles();
    final model = await modelDir();
    if (engine == null || !await modelReady()) {
      throw StateError('离线声音包还没下载完，先在声音设置里下载');
    }
    final modelFile = await _findFile(model, 'model.int8.onnx');
    final voicesFile = await _findFile(model, 'voices.bin');
    final tokensFile = await _findFile(model, 'tokens.txt');
    final dataDir = Directory('${model.path}/espeak-ng-data');
    final lexicon = await _findFile(model, 'lexicon-zh.txt');
    return _OfflineSynthesizer.synthesize(
      cApiPath: engine.cApi.path,
      onnxPath: engine.onnx.path,
      modelPath: modelFile!.path,
      voicesPath: voicesFile!.path,
      tokensPath: tokensFile!.path,
      dataDir: await dataDir.exists() ? dataDir.path : '',
      lexiconPath: lexicon?.path ?? '',
      text: text,
      speakerId: offlineSpeakerIdFor(style),
      speed: speed,
    );
  }
}

// ---- sherpa-onnx C API FFI（v2.0.4 c-api.h 布局） ----

final class _VitsConfig extends Struct {
  external Pointer<Utf8> model;
  external Pointer<Utf8> lexicon;
  external Pointer<Utf8> tokens;
  external Pointer<Utf8> dataDir;
  @Float()
  external double noiseScale;
  @Float()
  external double noiseScaleW;
  @Float()
  external double lengthScale;
  external Pointer<Utf8> dictDir;
}

final class _MatchaConfig extends Struct {
  external Pointer<Utf8> acousticModel;
  external Pointer<Utf8> vocoder;
  external Pointer<Utf8> lexicon;
  external Pointer<Utf8> tokens;
  external Pointer<Utf8> dataDir;
  @Float()
  external double noiseScale;
  @Float()
  external double lengthScale;
  external Pointer<Utf8> dictDir;
}

final class _KokoroConfig extends Struct {
  external Pointer<Utf8> model;
  external Pointer<Utf8> voices;
  external Pointer<Utf8> tokens;
  external Pointer<Utf8> dataDir;
  @Float()
  external double lengthScale;
  external Pointer<Utf8> dictDir;
  external Pointer<Utf8> lexicon;
  external Pointer<Utf8> lang;
}

final class _KittenConfig extends Struct {
  external Pointer<Utf8> model;
  external Pointer<Utf8> voices;
  external Pointer<Utf8> tokens;
  external Pointer<Utf8> dataDir;
  @Float()
  external double lengthScale;
  external Pointer<Utf8> lexicon;
}

final class _ZipvoiceConfig extends Struct {
  external Pointer<Utf8> tokens;
  external Pointer<Utf8> encoder;
  external Pointer<Utf8> decoder;
  external Pointer<Utf8> vocoder;
  external Pointer<Utf8> dataDir;
  external Pointer<Utf8> lexicon;
  @Float()
  external double featScale;
  @Float()
  external double tShift;
  @Float()
  external double targetRms;
  @Float()
  external double guidanceScale;
}

final class _PocketConfig extends Struct {
  external Pointer<Utf8> lmFlow;
  external Pointer<Utf8> lmMain;
  external Pointer<Utf8> encoder;
  external Pointer<Utf8> decoder;
  external Pointer<Utf8> textConditioner;
  external Pointer<Utf8> vocabJson;
  external Pointer<Utf8> tokenScoresJson;
  @Int32()
  external int voiceEmbeddingCacheCapacity;
}

final class _SupertonicConfig extends Struct {
  external Pointer<Utf8> durationPredictor;
  external Pointer<Utf8> textEncoder;
  external Pointer<Utf8> vectorEstimator;
  external Pointer<Utf8> vocoder;
  external Pointer<Utf8> ttsJson;
  external Pointer<Utf8> unicodeIndexer;
  external Pointer<Utf8> voiceStyle;
}

final class _ModelConfig extends Struct {
  external _VitsConfig vits;
  @Int32()
  external int numThreads;
  @Int32()
  external int debug;
  external Pointer<Utf8> provider;
  external _MatchaConfig matcha;
  external _KokoroConfig kokoro;
  external _KittenConfig kitten;
  external _ZipvoiceConfig zipvoice;
  external _PocketConfig pocket;
  external _SupertonicConfig supertonic;
}

final class _TtsConfig extends Struct {
  external _ModelConfig model;
  external Pointer<Utf8> ruleFsts;
  @Int32()
  external int maxNumSentences;
  external Pointer<Utf8> ruleFars;
  @Float()
  external double silenceScale;
}

final class _GeneratedAudio extends Struct {
  external Pointer<Float> samples;
  @Int32()
  external int n;
  @Int32()
  external int sampleRate;
}

typedef _CreateTtsNative = Pointer<Void> Function(Pointer<_TtsConfig>);
typedef _GenerateNative =
    Pointer<_GeneratedAudio> Function(
      Pointer<Void>,
      Pointer<Utf8>,
      Int32,
      Float,
    );
typedef _GenerateDart =
    Pointer<_GeneratedAudio> Function(
      Pointer<Void>,
      Pointer<Utf8>,
      int,
      double,
    );
typedef _DestroyAudioNative = Void Function(Pointer<_GeneratedAudio>);
typedef _DestroyAudioDart = void Function(Pointer<_GeneratedAudio>);

class _OfflineSynthesizer {
  static Isolate? _isolate;
  static SendPort? _port;
  static Future<void>? _starting;
  static var _nextId = 0;
  static final _pending = <int, Completer<Uint8List>>{};

  static void reset() {
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _port = null;
    _starting = null;
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('离线声音包已删除'));
      }
    }
    _pending.clear();
  }

  static Future<void> _ensureStarted() {
    if (_port != null) return Future.value();
    return _starting ??= () async {
      final ready = Completer<void>();
      final replies = ReceivePort();
      replies.listen((message) {
        if (message is SendPort) {
          _port = message;
          if (!ready.isCompleted) ready.complete();
          return;
        }
        if (message is List && message.length == 3) {
          final id = message[0] as int;
          final completer = _pending.remove(id);
          if (completer == null || completer.isCompleted) return;
          final error = message[2];
          if (error != null) {
            completer.completeError(StateError('$error'));
          } else {
            completer.complete(message[1] as Uint8List);
          }
        }
      });
      _isolate = await Isolate.spawn(_workerMain, replies.sendPort);
      await ready.future.timeout(const Duration(seconds: 30));
    }();
  }

  static Future<Uint8List> synthesize({
    required String cApiPath,
    required String onnxPath,
    required String modelPath,
    required String voicesPath,
    required String tokensPath,
    required String dataDir,
    required String lexiconPath,
    required String text,
    required int speakerId,
    required double speed,
  }) async {
    await _ensureStarted();
    final id = _nextId++;
    final completer = Completer<Uint8List>();
    _pending[id] = completer;
    _port!.send([
      id,
      cApiPath,
      onnxPath,
      modelPath,
      voicesPath,
      tokensPath,
      dataDir,
      lexiconPath,
      text,
      speakerId,
      speed,
    ]);
    return completer.future.timeout(
      const Duration(seconds: 120),
      onTimeout: () {
        _pending.remove(id);
        throw TimeoutException('离线合成超时');
      },
    );
  }
}

void _workerMain(SendPort replies) {
  final inbox = ReceivePort();
  replies.send(inbox.sendPort);
  Pointer<Void>? tts;
  String? loadedKey;
  _GenerateDart? generate;
  _DestroyAudioDart? destroyAudio;

  inbox.listen((message) {
    if (message is! List || message.length != 11) return;
    final id = message[0] as int;
    try {
      final cApiPath = message[1] as String;
      final onnxPath = message[2] as String;
      final modelPath = message[3] as String;
      final key = '$cApiPath|$modelPath';
      if (tts == null || loadedKey != key) {
        // 先加载 onnxruntime 再加载 c-api（其 DT_NEEDED 依赖），
        // 都按下载包内绝对路径，不进补丁预加载。
        DynamicLibrary.open(onnxPath);
        final lib = DynamicLibrary.open(cApiPath);
        final create = lib
            .lookupFunction<
              _CreateTtsNative,
              Pointer<Void> Function(Pointer<_TtsConfig>)
            >('SherpaOnnxCreateOfflineTts');
        generate = lib.lookupFunction<_GenerateNative, _GenerateDart>(
          'SherpaOnnxOfflineTtsGenerate',
        );
        destroyAudio = lib
            .lookupFunction<_DestroyAudioNative, _DestroyAudioDart>(
              'SherpaOnnxDestroyOfflineTtsGeneratedAudio',
            );
        final config = calloc<_TtsConfig>();
        final allocations = <Pointer<NativeType>>[config];
        Pointer<Utf8> utf8(String value) {
          if (value.isEmpty) return nullptr;
          final pointer = value.toNativeUtf8();
          allocations.add(pointer);
          return pointer;
        }

        config.ref.model.numThreads = 4;
        config.ref.model.provider = utf8('cpu');
        config.ref.model.kokoro.model = utf8(modelPath);
        config.ref.model.kokoro.voices = utf8(message[4] as String);
        config.ref.model.kokoro.tokens = utf8(message[5] as String);
        config.ref.model.kokoro.dataDir = utf8(message[6] as String);
        config.ref.model.kokoro.lengthScale = 1;
        config.ref.model.kokoro.lexicon = utf8(message[7] as String);
        config.ref.model.kokoro.lang = utf8('zh');
        // dict 目录（jieba 分词）在模型目录下，与 espeak 数据同级。
        final modelDirPath = modelPath.substring(0, modelPath.lastIndexOf('/'));
        if (Directory('$modelDirPath/dict').existsSync()) {
          config.ref.model.kokoro.dictDir = utf8('$modelDirPath/dict');
        }
        config.ref.maxNumSentences = 1;
        config.ref.silenceScale = 0.2;
        tts = create(config);
        for (final allocation in allocations) {
          calloc.free(allocation);
        }
        if (tts == nullptr) {
          throw StateError('离线引擎加载模型失败');
        }
        loadedKey = key;
      }
      final textPointer = (message[8] as String).toNativeUtf8();
      final audio = generate!(
        tts!,
        textPointer,
        message[9] as int,
        message[10] as double,
      );
      calloc.free(textPointer);
      if (audio == nullptr || audio.ref.n <= 0) {
        throw StateError('离线合成回空音频');
      }
      final wav = _wavBytes(
        audio.ref.samples.asTypedList(audio.ref.n),
        audio.ref.sampleRate,
      );
      destroyAudio!(audio);
      replies.send([id, wav, null]);
    } catch (e) {
      replies.send([id, null, '离线合成失败：$e']);
    }
  });
}

Uint8List _wavBytes(Float32List samples, int sampleRate) {
  final bytes = BytesBuilder();
  final header = ByteData(44);
  void writeAscii(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      header.setUint8(offset + i, text.codeUnitAt(i));
    }
  }

  writeAscii(0, 'RIFF');
  header.setUint32(4, 36 + samples.length * 2, Endian.little);
  writeAscii(8, 'WAVE');
  writeAscii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * 2, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  writeAscii(36, 'data');
  header.setUint32(40, samples.length * 2, Endian.little);
  bytes.add(header.buffer.asUint8List());
  final pcm = ByteData(samples.length * 2);
  for (var i = 0; i < samples.length; i++) {
    pcm.setInt16(
      i * 2,
      (samples[i].clamp(-1.0, 1.0) * 32767).round(),
      Endian.little,
    );
  }
  bytes.add(pcm.buffer.asUint8List());
  return bytes.takeBytes();
}
