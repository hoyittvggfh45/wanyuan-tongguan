import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// 离线朗读（sherpa-onnx + Piper 中文音色）落地状态。
///
/// 树内此前没有离线合成引擎：系统 TTS 在鸿蒙卓易通容器里静默
/// 不出声，自带朗读是在线 Edge（2026-12-30 用户问「在线朗读
/// 有没有离线朗读 tts」）。离线引擎本体是原生库
/// （libsherpa-onnx-c-api.so + libonnxruntime.so，arm64 约数十 MB）：
/// 塞进热补丁 bundle 会在启动预加载，加载失败整包补丁回滚拉黑，
/// 连带在线朗读修复一起吃不到——原生件随下一整包带（jniLibs +
/// sherpa_onnx_android_arm64 依赖），不在补丁里冒险。
/// 本文件先落地能热补丁的部分：离线音色入口、中文模型首次下载
/// 到应用存储并解包、引擎探针；引擎不在时明说，不假装能离线播。
const offlineTtsToneId = 'offline';
const offlineTtsModelName = 'vits-piper-zh_CN-xiao_ya-medium-int8';
const offlineTtsModelUrl =
    'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/'
    '$offlineTtsModelName.tar.bz2';
const offlineTtsModelBytes = 14016124;

enum OfflineTtsStatus {
  /// 原生引擎不在（等下一整包），模型可先下载。
  engineMissing,

  /// 引擎在、模型没下。
  modelMissing,

  /// 引擎与模型都齐，可离线合成。
  ready,
}

class OfflineTts {
  OfflineTts({Future<Directory> Function()? directoryProvider})
    : _directoryProvider = directoryProvider ?? _defaultDirectory;

  final Future<Directory> Function() _directoryProvider;

  static Future<Directory> _defaultDirectory() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/offline_tts');
    await dir.create(recursive: true);
    return dir;
  }

  /// 原生引擎探针：整包带了 sherpa 库、或补丁 native 件预加载后，
  /// 按库名能打开即在；打开失败就是不在，不抛给上层猜。
  static bool enginePresent() {
    if (!Platform.isAndroid) return false;
    try {
      DynamicLibrary.open('libsherpa-onnx-c-api.so');
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<Directory> modelDir() async {
    final base = await _directoryProvider();
    return Directory('${base.path}/$offlineTtsModelName');
  }

  Future<bool> modelReady() async {
    final dir = await modelDir();
    if (!await dir.exists()) return false;
    await for (final entry in dir.list(recursive: true)) {
      if (entry is File && entry.path.endsWith('.onnx')) return true;
    }
    return false;
  }

  Future<OfflineTtsStatus> status() async {
    if (!enginePresent()) return OfflineTtsStatus.engineMissing;
    return await modelReady()
        ? OfflineTtsStatus.ready
        : OfflineTtsStatus.modelMissing;
  }

  /// 模型首次下载（约 14MB）到应用存储并解包，不进补丁包。
  /// [onProgress] 回 0..1；已下载解包过直接返回模型目录。
  Future<Directory> ensureModel({
    void Function(double progress)? onProgress,
    http.Client? client,
  }) async {
    final dir = await modelDir();
    if (await modelReady()) return dir;
    final base = await _directoryProvider();
    await base.create(recursive: true);
    final archiveFile = File('${base.path}/$offlineTtsModelName.tar.bz2');
    final ownClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      final response = await httpClient.send(
        http.Request('GET', Uri.parse(offlineTtsModelUrl)),
      );
      if (response.statusCode != 200) {
        throw StateError('离线音色模型下载失败（HTTP ${response.statusCode}）');
      }
      final total = response.contentLength ?? offlineTtsModelBytes;
      var received = 0;
      final sink = archiveFile.openWrite();
      try {
        await for (final chunk in response.stream) {
          sink.add(chunk);
          received += chunk.length;
          if (total > 0) onProgress?.call(received / total);
        }
      } finally {
        await sink.close();
      }
    } finally {
      if (ownClient) httpClient.close();
    }
    final bytes = await archiveFile.readAsBytes();
    if (bytes.length != offlineTtsModelBytes) {
      throw StateError(
        '离线音色模型下载不完整（${bytes.length}/$offlineTtsModelBytes 字节），重试',
      );
    }
    final tar = BZip2Decoder().decodeBytes(bytes);
    final archive = TarDecoder().decodeBytes(tar);
    for (final entry in archive) {
      if (!entry.isFile) continue;
      final out = File('${base.path}/${entry.name}');
      await out.parent.create(recursive: true);
      await out.writeAsBytes(entry.content as List<int>, flush: true);
    }
    if (!await modelReady()) {
      throw StateError('离线音色模型解包后没找到 .onnx 模型文件');
    }
    return dir;
  }

  /// 离线合成入口。引擎随下一整包带齐后在此接 sherpa OfflineTts
  /// （模型目录见 [ensureModel]，合成 wav 喂原生听书页渐进播放）；
  /// 现在引擎不在就明说缺什么，不合成静音假装。
  Future<Never> synthesizeUnavailable() async {
    final current = await status();
    throw StateError(switch (current) {
      OfflineTtsStatus.engineMissing =>
        '离线朗读引擎还没随整包带上（sherpa-onnx 原生库），'
            '先用在线朗读；离线中文模型可先下载，整包更新后即可离线听',
      OfflineTtsStatus.modelMissing => '离线音色模型还没下载，下载后可离线朗读',
      OfflineTtsStatus.ready => '离线朗读引擎已就绪',
    });
  }
}
