// 壳加密加固 A 档 + B 精简版（2026-12-18 下一版子批，方案见
// ~/workspace/hongmeng/shell_hardening_20261218/REPORT.md）。
//
// 做什么：
// 1. 资产加密容器 HMENC1（AES-256-GCM）：site_library/roster/
//    内置规则/jars 清单等明文资产构建期加密成 *.hmenc，运行时
//    双读——先找 .hmenc 解密，没有再读明文原路径。旧包/旧补丁/
//    本地开发无加密资产时行为与从前一字不差，绝不因加固打不开。
// 2. 密钥分片：主密钥不入仓明文。Dart 侧一份掩码分片、原生
//    Kotlin 一份掩码分片（fqapp/hardening 通道回掩码字节），
//    运行时异或重组；原生通道缺席（旧基线热补丁/iOS/单测）时
//    用 Dart 内第二份不同掩码的兜底分片，保证双读不断链。
//    主密钥本体只存签名备份目录（600 权限），加密脚本从那里读。
// 3. 字符串加密：服务端地址/接口路径类常量编译期异或编码、
//    运行时解（hmObfString），配合 --obfuscate 断字符串检索。
//    解出值与旧常量逐字相同，鉴权派生链不受影响。
// 4. 完整性自检多点（启动/鉴权后/热补丁应用前）：签名指纹、
//    关键文件哈希只记录+降级标记，永不硬崩、永不挡启动。
// 5. root/Frida/注入软检测：只打分记录，不硬杀（卓易通容器
//    特征与注入相似，硬杀必误杀真机）。
// 6. B 精简版 libapp 加密存放：开关默认关
//    （--dart-define=HM_LIBAPP_ENC=true 才开），原生解密短窗
//    加载；卓易通兼容未真机验前不许默认开。
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';

import '../services/hot_asset_override.dart';
import 'package:pointycastle/export.dart' as pc;

import '../services/app_log.dart';

/// B 精简版开关：libapp 加密存放+原生解密短窗。默认关——
/// 卓易通容器内解密落盘路径/引擎加载未真机验，默认开有
/// 下一版打不开的风险（2026-12-18 子批明示）。
const bool kLibAppEncryptedStorageEnabled = bool.fromEnvironment(
  'HM_LIBAPP_ENC',
  defaultValue: false,
);

/// 容器魔数 HMENC1 + 两字节保留。
const List<int> kHmEncMagic = <int>[
  0x48, 0x4D, 0x45, 0x4E, 0x43, 0x31, 0x00, 0x00,
];

/// 头长：magic8 + ver1 + keyId8 + nonce12 = 29，尾 tag16。
const int kHmEncHeaderLen = 29;
const int kHmEncTagLen = 16;

/// 本版密钥标识（主密钥 SHA-256 前 8 字节 hex），容器头里
/// 同值；轮换密钥时新旧双读靠它分辨，不靠猜。
const String kHmKeyId = '149f9595a2e7d470';

// 掩码分片（非明文）：A 分片与 B 分片异或 = 主密钥。
// 掩码流 = SHA256(seed||counter小端) 拼接，与加密脚本同口径。
const List<int> _maskedShardA = <int>[199,101,151,145,145,128,9,131,1,139,33,250,237,228,167,138,3,79,66,19,224,114,108,79,7,114,117,108,184,155,13,171];
const List<int> _maskedShardBFallback = <int>[87,129,17,223,41,114,58,192,190,120,64,113,89,35,10,17,10,250,217,100,229,137,146,243,189,163,201,146,194,153,160,100];

Uint8List _unmask(List<int> masked, String seed) {
  final out = Uint8List(masked.length);
  var offset = 0;
  var counter = 0;
  while (offset < masked.length) {
    final block = sha256
        .convert(<int>[
          ...utf8.encode(seed),
          counter & 0xff,
          (counter >> 8) & 0xff,
          (counter >> 16) & 0xff,
          (counter >> 24) & 0xff,
        ])
        .bytes;
    for (var i = 0; i < block.length && offset < masked.length; i++) {
      out[offset] = masked[offset] ^ block[i];
      offset++;
    }
    counter++;
  }
  return out;
}

Uint8List _xor(List<int> a, List<int> b) {
  final out = Uint8List(a.length);
  for (var i = 0; i < a.length; i++) {
    out[i] = a[i] ^ b[i % b.length];
  }
  return out;
}

/// 字符串常量解码：base64 异或密钥流（seed 逐串不同）。
/// 编码侧见 scripts/hardening/hmenc.py obf 子命令。
String hmObfString(String encoded, String seed) {
  final masked = base64Decode(encoded);
  return utf8.decode(_unmask(masked, seed));
}

class HmEnc {
  HmEnc._();

  static Uint8List? _cachedKey;
  static Future<Uint8List>? _keyFuture;

  /// 测试注入密钥（绕过分片重组）。
  static Uint8List? debugKeyOverride;

  static bool isContainer(List<int> bytes) {
    if (bytes.length < kHmEncHeaderLen + kHmEncTagLen) return false;
    for (var i = 0; i < kHmEncMagic.length; i++) {
      if (bytes[i] != kHmEncMagic[i]) return false;
    }
    return bytes[8] == 1;
  }

  static String? containerKeyId(List<int> bytes) {
    if (!isContainer(bytes)) return null;
    return bytes
        .sublist(9, 17)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  /// 重组主密钥：原生分片优先，通道缺席/超时用 Dart 兜底分片。
  /// 永不抛错——拿不到原生分片不许挡资产装载。
  static Future<Uint8List> masterKey() {
    final override = debugKeyOverride;
    if (override != null) return Future<Uint8List>.value(override);
    final cached = _cachedKey;
    if (cached != null) return Future<Uint8List>.value(cached);
    return _keyFuture ??= () async {
      final shardA = _unmask(_maskedShardA, 'hm-mask-dart-a-v1');
      Uint8List? shardB;
      try {
        const channel = MethodChannel('fqapp/hardening');
        final masked = await channel
            .invokeMethod<Uint8List>('shardB')
            .timeout(const Duration(seconds: 3));
        if (masked != null && masked.length == 32) {
          shardB = _unmask(masked, 'hm-mask-native-b-v1');
        }
      } catch (_) {
        shardB = null;
      }
      shardB ??= _unmask(_maskedShardBFallback, 'hm-mask-dart-b-fallback-v1');
      return _cachedKey = _xor(shardA, shardB);
    }();
  }

  /// 同步重组（纯 Dart 分片）：热补丁验包等同步路径用，
  /// 与 masterKey 同结果（原生分片与兜底分片同值异掩码）。
  static Uint8List masterKeySync() {
    final override = debugKeyOverride;
    if (override != null) return override;
    final cached = _cachedKey;
    if (cached != null) return cached;
    final shardA = _unmask(_maskedShardA, 'hm-mask-dart-a-v1');
    final shardB = _unmask(_maskedShardBFallback, 'hm-mask-dart-b-fallback-v1');
    return _cachedKey = _xor(shardA, shardB);
  }

  /// 加密成 HMENC1 容器。purpose 进 AAD，容器挪作他用解不开。
  static Uint8List encrypt(
    List<int> plain, {
    required String purpose,
    Uint8List? key,
    List<int>? nonce,
  }) {
    final k = key ?? masterKeySync();
    final n = nonce ?? _randomNonce();
    final cipher = pc.GCMBlockCipher(pc.AESEngine())
      ..init(
        true,
        pc.AEADParameters(
          pc.KeyParameter(k),
          128,
          Uint8List.fromList(n),
          Uint8List.fromList(utf8.encode(purpose)),
        ),
      );
    final ct = cipher.process(Uint8List.fromList(plain));
    final keyId = sha256.convert(k).bytes.sublist(0, 8);
    return Uint8List.fromList(<int>[
      ...kHmEncMagic,
      1,
      ...keyId,
      ...n,
      ...ct,
    ]);
  }

  /// 解容器；不是容器/密钥不对/被篡改回 null，不抛错。
  static Uint8List? decrypt(
    List<int> bytes, {
    required String purpose,
    Uint8List? key,
  }) {
    if (!isContainer(bytes)) return null;
    try {
      final k = key ?? masterKeySync();
      final nonce = bytes.sublist(17, 29);
      final cipher = pc.GCMBlockCipher(pc.AESEngine())
        ..init(
          false,
          pc.AEADParameters(
            pc.KeyParameter(k),
            128,
            Uint8List.fromList(nonce),
            Uint8List.fromList(utf8.encode(purpose)),
          ),
        );
      return cipher.process(Uint8List.fromList(bytes.sublist(29)));
    } catch (_) {
      return null;
    }
  }

  /// 双读核心：容器就解密，明文原样返回。解密失败回 null，
  /// 调用方走明文/兜底路，不硬崩。
  static Uint8List? maybeDecrypt(
    List<int> bytes, {
    required String purpose,
    Uint8List? key,
  }) {
    if (!isContainer(bytes)) return Uint8List.fromList(bytes);
    return decrypt(bytes, purpose: purpose, key: key);
  }

  static List<int> _randomNonce() {
    final rng = Random.secure();
    return List<int>.generate(12, (_) => rng.nextInt(256));
  }
}

/// 隔离线程解密入口（compute 要求顶层函数）：大资产
/// AES-GCM 不占主线程，首屏不冻结（2026-12-18 卡死定根）。
Uint8List? _decryptContainerJob(
  ({Uint8List bytes, String purpose, Uint8List key}) job,
) {
  return HmEnc.decrypt(job.bytes, purpose: job.purpose, key: job.key);
}

/// 资产双读装载：先 `path.hmenc` 解密，没有/解不开再读
/// 明文 `path`（明文若本身是容器也解）。purpose=资产路径，
/// 与 scripts/hardening/encrypt_assets.py 同口径。
class HardeningAssets {
  HardeningAssets._();

  /// 构建期加密的资产清单（与加密脚本 TARGETS 一字不差）。
  static const List<String> encryptedAssetPaths = <String>[
    'assets/site_library/roster.json',
    'assets/site_library/site_library.sql.gz',
    'assets/haikuo_builtin_rules.json',
    'assets/builtin_sites/modules.json',
    'assets/builtin_sites/film_sites_moved.json',
    'assets/unified_video_categories.json',
    'assets/jars/zakatv.jar',
    'assets/jars/youtube.jar',
    'assets/jars/one.jar',
    'assets/config/config.json',
    'assets/config/filter.json',
    'assets/detect/rules.json',
    'assets/onekey_templates.json',
  ];

  /// 大容器解密阈值（2026-12-18 群报149进软件卡死定根）：
  /// AES-256-GCM 是纯 Dart 同步运算，site_library.sql.gz
  /// 11MB + zakatv.jar 8.4MB + 分类 4.6MB 首装全挤主线程
  /// 解密，界面整段冻结拉丝。≥256KB 进隔离线程解，主线程
  /// 只等结果；小资产同步解免隔离启动开销。
  static const int isolateDecryptThreshold = 256 * 1024;

  /// 解密结果进程内缓存（只缓存默认 rootBundle 路径）：
  /// 同一资产启动链多处读（装库/校验/兜底）只解一次。
  static final Map<String, Future<ByteData>> _cache =
      <String, Future<ByteData>>{};

  /// 大容器解密串行队列（2026-12-18 149卡完闪退定根之三）：
  /// 首装多处同时读大资产时多个隔离线程并行各复制一份
  /// 11MB/8.4MB/4.6MB 明密文，卓易通容器内存吃紧可被系统
  /// 杀进程表现为闪退。大解密排队逐个跑，峰值只一份。
  static Future<void> _bigDecryptQueue = Future<void>.value();

  static Future<Uint8List?> _decryptMaybeIsolate(
    Uint8List encBytes,
    String path,
  ) async {
    if (encBytes.length < isolateDecryptThreshold) {
      return HmEnc.decrypt(encBytes, purpose: path);
    }
    final previous = _bigDecryptQueue;
    final gate = Completer<void>();
    _bigDecryptQueue = gate.future;
    try {
      await previous;
      try {
        return await compute(_decryptContainerJob, (
          bytes: encBytes,
          purpose: path,
          key: HmEnc.masterKeySync(),
        ));
      } catch (_) {
        // 隔离线程不可用（极端环境）：回落同步解，不挡装载。
        return HmEnc.decrypt(encBytes, purpose: path);
      }
    } finally {
      gate.complete();
    }
  }

  static Future<ByteData> loadBytes(
    String path, {
    AssetBundle? bundle,
  }) {
    if (bundle == null) {
      return _cache.putIfAbsent(path, () {
        final future = _loadBytes(path, rootBundle);
        // 失败不缓存：下次读重试，不把一次失败钉死整场会话。
        unawaited(future.then<void>((data) {
          // 大资产明文不常驻（149闪退定根之三）：启动链读完
          // 90秒后释放缓存，24MB明文不整场占内存；再读重解。
          if (data.lengthInBytes >= isolateDecryptThreshold) {
            Timer(const Duration(seconds: 90), () {
              if (identical(_cache[path], future)) _cache.remove(path);
            });
          }
        }, onError: (_) {
          _cache.remove(path);
        }));
        return future;
      });
    }
    return _loadBytes(path, bundle);
  }

  static Future<ByteData> _loadBytes(String path, AssetBundle b) async {
    // 热更新资产覆盖层优先（补丁包 assets/**）：覆盖的
    // .hmenc/明文都先于包内，资产随热更新下发不用整包。
    if (identical(b, rootBundle)) {
      final overrideEnc =
          await HotAssetOverride.loadOverride('$path.hmenc');
      if (overrideEnc != null) {
        final encBytes = overrideEnc.buffer.asUint8List(
          overrideEnc.offsetInBytes,
          overrideEnc.lengthInBytes,
        );
        final plain = HmEnc.isContainer(encBytes)
            ? await _decryptMaybeIsolate(encBytes, path)
            : null;
        if (plain != null) return ByteData.sublistView(plain);
      }
      final override = await HotAssetOverride.loadOverride(path);
      if (override != null) {
        final bytes = override.buffer.asUint8List(
          override.offsetInBytes,
          override.lengthInBytes,
        );
        if (HmEnc.isContainer(bytes)) {
          final plain = await _decryptMaybeIsolate(bytes, path);
          if (plain != null) return ByteData.sublistView(plain);
          throw StateError('资产容器解密失败: $path');
        }
        return override;
      }
    }
    // 加密版优先。
    try {
      final enc = await b.load('$path.hmenc');
      final encBytes =
          enc.buffer.asUint8List(enc.offsetInBytes, enc.lengthInBytes);
      // .hmenc 在场就必须是真容器：坏容器/假容器回落明文，
      // 不把垃圾字节当资产交出去。
      final plain = HmEnc.isContainer(encBytes)
          ? await _decryptMaybeIsolate(encBytes, path)
          : null;
      if (plain != null) return ByteData.sublistView(plain);
      AppLog.w('hardening', '资产容器解密失败，回落明文: $path');
    } catch (_) {
      // 无 .hmenc（旧包/开发树）：走明文，正常路径不打扰。
    }
    final data = await b.load(path);
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    if (HmEnc.isContainer(bytes)) {
      final plain = await _decryptMaybeIsolate(bytes, path);
      if (plain != null) return ByteData.sublistView(plain);
      throw StateError('资产容器解密失败: $path');
    }
    return data;
  }

  static Future<String> loadString(
    String path, {
    AssetBundle? bundle,
  }) async {
    final data = await loadBytes(path, bundle: bundle);
    return utf8.decode(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }
}

/// 完整性自检结果：只降级不硬崩。degraded=true 时内置源
/// 解密类敏感动作应收紧（记录+上报），界面与播放照常。
class HardeningIntegrity {
  const HardeningIntegrity({
    required this.point,
    required this.signatureKnown,
    required this.fileHashes,
    required this.riskScore,
    required this.signals,
  });

  /// 检查点：startup / auth / hotpatch。
  final String point;

  /// 签名指纹是否在官方集合内（集合为空=未配置，不判负）。
  final bool signatureKnown;

  /// 关键文件 SHA-256（libapp/dex 等，原生侧算）。
  final Map<String, String> fileHashes;

  /// 软检测打分 0..100，只记录。
  final int riskScore;
  final List<String> signals;

  bool get degraded => !signatureKnown || riskScore >= 60;
}

/// 软检测打分（纯函数可测）：root/Frida/注入/调试特征逐项
/// 加分，卓易通容器特征不计分。永不据此硬杀进程。
int hardeningRiskScore(Map<String, Object?> signals) {
  var score = 0;
  if (signals['debugger'] == true) score += 30;
  if (signals['tracerPid'] is num && (signals['tracerPid'] as num) > 0) {
    score += 30;
  }
  if (signals['frida'] == true) score += 40;
  if (signals['xposed'] == true) score += 25;
  if (signals['root'] == true) score += 15;
  if (signals['emulator'] == true) score += 10;
  if (signals['testKeys'] == true) score += 10;
  return score > 100 ? 100 : score;
}

class HardeningService {
  HardeningService._();
  static final HardeningService instance = HardeningService._();

  HardeningIntegrity? lastResult;
  bool get degraded => lastResult?.degraded ?? false;

  /// 多点自检：启动/鉴权后/热补丁应用前各调一次。任何异常
  /// 吞掉记日志——自检本身绝不挡启动（卓易通误杀防线）。
  Future<HardeningIntegrity?> check(String point) async {
    try {
      const channel = MethodChannel('fqapp/hardening');
      final raw = await channel
          .invokeMapMethod<String, Object?>('integrity')
          .timeout(const Duration(seconds: 5));
      if (raw == null) return null;
      final signatures = <String>{
        if (raw['signatures'] is List)
          ...(raw['signatures'] as List).whereType<String>().map(
            (s) => s.toLowerCase(),
          ),
      };
      // 官方指纹集合经构建注入（CI secret/本地私有配置），
      // 未注入时不判负——测试版/本地包签名不同不能误降级。
      const expected = String.fromEnvironment('HM_EXPECTED_SIGNERS');
      final expectedSet = expected
          .split(',')
          .map((s) => s.trim().toLowerCase())
          .where((s) => s.isNotEmpty)
          .toSet();
      final signatureKnown =
          expectedSet.isEmpty || signatures.intersection(expectedSet).isNotEmpty;
      final hashes = <String, String>{};
      if (raw['fileHashes'] is Map) {
        (raw['fileHashes'] as Map).forEach((k, v) {
          if (k is String && v is String) hashes[k] = v;
        });
      }
      final signalsMap = <String, Object?>{};
      if (raw['signals'] is Map) {
        (raw['signals'] as Map).forEach((k, v) {
          if (k is String) signalsMap[k] = v;
        });
      }
      final score = hardeningRiskScore(signalsMap);
      final signalNames = <String>[
        for (final e in signalsMap.entries)
          if (e.value == true ||
              (e.key == 'tracerPid' && e.value is num && (e.value as num) > 0))
            e.key,
      ];
      final result = HardeningIntegrity(
        point: point,
        signatureKnown: signatureKnown,
        fileHashes: hashes,
        riskScore: score,
        signals: signalNames,
      );
      lastResult = result;
      AppLog.i(
        'hardening',
        '自检[$point] 签名${signatureKnown ? "已知" : "未知"} '
            '风险分$score 信号$signalNames 哈希${hashes.keys.toList()}'
            '${result.degraded ? "（降级标记，不硬崩）" : ""}',
      );
      return result;
    } catch (error) {
      AppLog.w('hardening', '自检[$point]不可用（旧基线/非Android），跳过: $error');
      return null;
    }
  }
}
