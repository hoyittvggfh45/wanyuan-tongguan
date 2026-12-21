/// 磁力边下边播引擎客户端（2026-12-21 用户令：去段德那边
/// 下载 APK 看别人怎么播放磁力、我们的数据库有磁力也要能
/// 播放）。
///
/// 逆向结论（DsPlayer 1.3.7 APK + 其官方插件市场磁力插件
/// 1.0.2）：磁力不在壳里，是外置纯 .so 插件——Go
/// anacrolix/torrent 引擎 + C ABI（dm_*），详情期解析出种子
/// 文件列表、播放期本机 HTTP Range 流边下边播、状态行回报
/// 进度/速率/节点、停止删媒体留 .torrent、单任务串行。
///
/// 本壳照同一行为口径自写：引擎源码在 native/magnet_engine
/// （自有 C ABI hm_*，传输层同为开源 anacrolix/torrent
/// MPL-2.0），.so 随整包 jniLibs / 热补丁 bundle native/*.so
/// 下发；本文件只做 FFI 绑定与状态文案，阻塞调用（解析/起
/// 播等元数据）一律进 isolate，不卡界面。引擎不在（旧基线
/// 没带 .so）时 [available] 为 false，调用方回落 115 离线
/// 链，不留假入口。数据库磁力、JavDB 磁力、挂载库磁力共
/// 用这一条路，不再必须登 115 才能播。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path_provider/path_provider.dart';

/// 种子内一个文件。
class MagnetP2pFile {
  const MagnetP2pFile({
    required this.index,
    required this.name,
    required this.size,
  });

  final int index;
  final String name;
  final int size;

  bool get isVideo => magnetP2pIsVideoName(name);
}

const _videoExts = {
  '.mp4',
  '.mkv',
  '.avi',
  '.mov',
  '.wmv',
  '.flv',
  '.webm',
  '.m4v',
  '.ts',
  '.rmvb',
  '.mpg',
  '.mpeg',
  '.3gp',
};

bool magnetP2pIsVideoName(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0) return false;
  return _videoExts.contains(name.substring(dot).toLowerCase());
}

/// 种子文件列表里挑正片：最大视频文件；没有视频挑最大文件；
/// 空表回 null。引擎侧同口径，Dart 侧再挑一次供详情展开
/// 文件列表时标默认集。
MagnetP2pFile? pickMagnetP2pVideoFile(List<MagnetP2pFile> files) {
  MagnetP2pFile? best;
  for (final f in files) {
    if (!f.isVideo) continue;
    if (best == null || f.size > best.size) best = f;
  }
  if (best != null) return best;
  for (final f in files) {
    if (best == null || f.size > best.size) best = f;
  }
  return best;
}

/// 一次边下边播会话：[url] 是本机 HTTP 流地址，直接喂播放
/// 器（Range/206，可拖已下载区间）。
class MagnetP2pSession {
  const MagnetP2pSession({
    required this.handle,
    required this.url,
    required this.name,
    required this.size,
    required this.files,
  });

  final int handle;
  final String url;
  final String name;
  final int size;
  final List<MagnetP2pFile> files;
}

/// 引擎状态一帧（状态行文案由 [magnetP2pStatusText] 合成）。
class MagnetP2pStats {
  const MagnetP2pStats({
    required this.progress,
    required this.downRate,
    required this.peers,
    required this.completed,
    required this.size,
  });

  /// 0..1。
  final double progress;

  /// 字节/秒。
  final int downRate;
  final int peers;
  final int completed;
  final int size;
}

/// 状态行文案：磁力 1% · 457 KB/s · 6 节点（照 DsPlayer
/// 状态行口径，数字全是引擎实报，不编造）。
String magnetP2pStatusText(MagnetP2pStats stats) {
  final pct = (stats.progress * 100).clamp(0, 100).toStringAsFixed(0);
  return '磁力 $pct% · ${_rateText(stats.downRate)} · ${stats.peers} 节点';
}

String _rateText(int bytesPerSecond) {
  if (bytesPerSecond <= 0) return '0 KB/s';
  if (bytesPerSecond < 1024 * 1024) {
    return '${(bytesPerSecond / 1024).toStringAsFixed(0)} KB/s';
  }
  return '${(bytesPerSecond / 1024 / 1024).toStringAsFixed(1)} MB/s';
}

/// 引擎 JSON 回包解析（纯函数，单测直验）：state=ok 才算成，
/// 其余把 error 带出来给上层转中文。
({bool ok, String error, Map<String, dynamic> json}) parseMagnetEngineReply(
  String raw,
) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      return (ok: false, error: '引擎回包不是对象', json: const {});
    }
    final ok = decoded['state'] == 'ok';
    return (
      ok: ok,
      error: ok ? '' : (decoded['error']?.toString() ?? '引擎失败'),
      json: decoded,
    );
  } catch (_) {
    return (ok: false, error: '引擎回包解析失败', json: const {});
  }
}

List<MagnetP2pFile> magnetP2pFilesOf(Map<String, dynamic> json) {
  final raw = json['files'];
  if (raw is! List) return const [];
  return [
    for (final row in raw)
      if (row is Map)
        MagnetP2pFile(
          index: (row['index'] as num?)?.toInt() ?? 0,
          name: row['name']?.toString() ?? '',
          size: (row['size'] as num?)?.toInt() ?? 0,
        ),
  ];
}

typedef _InitNative = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _ParseNative = Pointer<Utf8> Function(Pointer<Utf8>, Int32);
typedef _StartNative = Pointer<Utf8> Function(Pointer<Utf8>, Int32, Int32);
typedef _StatsNative = Pointer<Utf8> Function(Int64);
typedef _StopNative = Pointer<Utf8> Function(Int64, Int32);
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _AbiNative = Int32 Function();

class _Bindings {
  _Bindings(DynamicLibrary lib)
    : abiVersion = lib.lookupFunction<_AbiNative, int Function()>(
        'hm_abi_version',
      ),
      init = lib
          .lookupFunction<_InitNative, Pointer<Utf8> Function(Pointer<Utf8>)>(
            'hm_init',
          ),
      parse = lib
          .lookupFunction<
            _ParseNative,
            Pointer<Utf8> Function(Pointer<Utf8>, int)
          >('hm_parse'),
      start = lib
          .lookupFunction<
            _StartNative,
            Pointer<Utf8> Function(Pointer<Utf8>, int, int)
          >('hm_start'),
      stats = lib.lookupFunction<_StatsNative, Pointer<Utf8> Function(int)>(
        'hm_stats',
      ),
      stop = lib.lookupFunction<_StopNative, Pointer<Utf8> Function(int, int)>(
        'hm_stop',
      ),
      free = lib.lookupFunction<_FreeNative, void Function(Pointer<Utf8>)>(
        'hm_free',
      );

  final int Function() abiVersion;
  final Pointer<Utf8> Function(Pointer<Utf8>) init;
  final Pointer<Utf8> Function(Pointer<Utf8>, int) parse;
  final Pointer<Utf8> Function(Pointer<Utf8>, int, int) start;
  final Pointer<Utf8> Function(int) stats;
  final Pointer<Utf8> Function(int, int) stop;
  final void Function(Pointer<Utf8>) free;

  String consume(Pointer<Utf8> ptr) {
    if (ptr == nullptr) return '{"state":"error","error":"null reply"}';
    try {
      return ptr.toDartString();
    } finally {
      free(ptr);
    }
  }
}

_Bindings? _openBindings() {
  if (!Platform.isAndroid && !Platform.isLinux) return null;
  try {
    final lib = DynamicLibrary.open('libhmagnet.so');
    final bindings = _Bindings(lib);
    if (bindings.abiVersion() != 1) return null;
    return bindings;
  } catch (_) {
    return null;
  }
}

/// 磁力边下边播引擎（单例，单任务串行与引擎侧同口径）。
class MagnetP2pEngine {
  MagnetP2pEngine._();

  static final MagnetP2pEngine instance = MagnetP2pEngine._();

  bool? _available;
  String? _cacheDir;

  /// 引擎 .so 在不在（整包 jniLibs 或热补丁 native 预加载）。
  /// 不在时调用方回落 115 离线链。
  bool get available {
    _available ??= _openBindings() != null;
    return _available!;
  }

  Future<String> _ensureCacheDir() async {
    if (_cacheDir != null) return _cacheDir!;
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/magnet_cache');
    await dir.create(recursive: true);
    _cacheDir = dir.path;
    return dir.path;
  }

  /// 解析磁力出种子文件列表（详情展开用）；失败/超时回空表
  /// 加原因，不抛。
  Future<({List<MagnetP2pFile> files, String error})> parse(
    String magnet, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (!available) return (files: const <MagnetP2pFile>[], error: '磁力引擎未安装');
    final cacheDir = await _ensureCacheDir();
    final raw = await Isolate.run(() {
      final b = _openBindings();
      if (b == null) return '{"state":"error","error":"engine missing"}';
      final dirPtr = cacheDir.toNativeUtf8();
      try {
        b.consume(b.init(dirPtr));
      } finally {
        malloc.free(dirPtr);
      }
      final magnetPtr = magnet.toNativeUtf8();
      try {
        return b.consume(b.parse(magnetPtr, timeout.inMilliseconds));
      } finally {
        malloc.free(magnetPtr);
      }
    });
    final reply = parseMagnetEngineReply(raw);
    if (!reply.ok) return (files: const <MagnetP2pFile>[], error: reply.error);
    return (files: magnetP2pFilesOf(reply.json), error: '');
  }

  /// 开始边下边播：[fileIndex] <0 自动挑最大视频文件。逐条
  /// 磁力试由调用方负责；本方法失败回 null 加原因。
  Future<({MagnetP2pSession? session, String error})> start(
    String magnet, {
    int fileIndex = -1,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    if (!available) return (session: null, error: '磁力引擎未安装');
    final cacheDir = await _ensureCacheDir();
    final raw = await Isolate.run(() {
      final b = _openBindings();
      if (b == null) return '{"state":"error","error":"engine missing"}';
      final dirPtr = cacheDir.toNativeUtf8();
      try {
        b.consume(b.init(dirPtr));
      } finally {
        malloc.free(dirPtr);
      }
      final magnetPtr = magnet.toNativeUtf8();
      try {
        return b.consume(b.start(magnetPtr, fileIndex, timeout.inMilliseconds));
      } finally {
        malloc.free(magnetPtr);
      }
    });
    final reply = parseMagnetEngineReply(raw);
    if (!reply.ok) return (session: null, error: reply.error);
    final json = reply.json;
    final url = json['url']?.toString() ?? '';
    if (url.isEmpty) return (session: null, error: '引擎没给出播放地址');
    return (
      session: MagnetP2pSession(
        handle: (json['handle'] as num?)?.toInt() ?? 0,
        url: url,
        name: json['name']?.toString() ?? '',
        size: (json['size'] as num?)?.toInt() ?? 0,
        files: magnetP2pFilesOf(json),
      ),
      error: '',
    );
  }

  /// 状态一帧（状态行轮询用，轻调用不进 isolate）。
  MagnetP2pStats? stats(int handle) {
    final b = _openBindings();
    if (b == null) return null;
    final reply = parseMagnetEngineReply(b.consume(b.stats(handle)));
    if (!reply.ok) return null;
    final json = reply.json;
    return MagnetP2pStats(
      progress: (json['progress'] as num?)?.toDouble() ?? 0,
      downRate: (json['downRate'] as num?)?.toInt() ?? 0,
      peers: (json['peers'] as num?)?.toInt() ?? 0,
      completed: (json['completed'] as num?)?.toInt() ?? 0,
      size: (json['size'] as num?)?.toInt() ?? 0,
    );
  }

  /// 停止会话：删媒体留 .torrent（下次同磁力秒开元数据）。
  void stop(int handle, {bool deleteMedia = true}) {
    final b = _openBindings();
    if (b == null) return;
    b.consume(b.stop(handle, deleteMedia ? 1 : 0));
  }
}
