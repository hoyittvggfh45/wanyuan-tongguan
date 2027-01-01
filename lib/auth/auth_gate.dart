import 'dart:async';
import '../services/hot_asset_override.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:pointycastle/export.dart' as pc;

import '../services/platform_channel.dart';
import '../services/app_variant.dart';
import '../services/shell_only.dart';
import 'auth_seed.dart';
import 'package_auth.dart';
import 'tg_auth_config.dart';

/// 官方包名。四壳同步时只改这一行。
const String kAuthOfficialPackage = 'com.hongmeng.shijie';

/// 2027.1.1 独立包名（与稳定版共存，2027-01-01 用户令）：
/// 同为官方包，鉴权门放行；桌面名同为鸿蒙视界。
const String kAuth2027Package = 'com.hongmeng.shijie2027';

/// 鉴权核心候选文件：按自身签名命中哪把钥各自解密。
/// 2026-12-18 用户令下一版换签名、不覆盖安装：149 起单签新钥；2027-01-01 证书再换新（指纹 1c362b1b…ba01），
/// core_v3 已按新指纹重派生，核心只留
/// core_v3.bin（按新指纹派生）；旧核心 core/core_1285/core_v2/
/// core_local 随 149 摘除，旧钥重签的新代码包解不开核心，
/// 换签名斩断旧路。预设100核心包去留待用户裁决，暂保留。
const List<String> kAuthCoreAssets = <String>[
  'assets/auth/core_v3.bin',
];

/// 机器人预设100签名证书核心包（2026-12-17 用户令：机器人预设
/// 100个签名证书、用户领取可选签名）。领取选预设证书的包由云端
/// 用所选证书重签再注入鉴权 ID，自身签名指纹不是官方钥，核心
/// 须按该指纹派生才解得开——100 张证书各一份核心打包在此文件
/// （tools/gen_preset100_cores.py 生成，格式 ZKP1+count+len+blob）。
/// 141 及以前没带此资产，选预设证书装上核心解不开闪退，机器人
/// 只对带此资产的版本（142 起）开放选签名。
const String kAuthPreset100CoreAsset = 'assets/auth/core_preset100.bin';

/// 鉴权门判定结果。
enum AuthVerdict {
  /// 放行（进主界面；TG 鉴权未过时由 2 分钟退出计时兜底）。
  allowed,

  /// 闪退：包名不符 / 核心解不开——确定是改包，直接退出进程。
  tampered,

  /// 暂时不可用：包信息通道读不到/签名读数为空（首启卡顿、
  /// 通道未就绪）。不是改包证据，不许闪退，进启动错误页重试
  /// （2026-12-18 用户报149卡完了还闪退定根之一：旧口径
  /// probe 读不到即判篡改杀进程，卡顿后通道慢一拍就闪退）。
  retryable,
}

/// 鉴权核心解锁出来的启动配置。
class AuthBoot {
  const AuthBoot({required this.version, required this.seed});

  final int version;
  final String seed;

  static AuthBoot? parse(String json) {
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      final version = (map['v'] as num?)?.toInt() ?? 0;
      final seed = '${map['seed'] ?? ''}';
      if (version < 1 || seed.length < 16) return null;
      return AuthBoot(version: version, seed: seed);
    } catch (_) {
      return null;
    }
  }
}

/// 鉴权门结果。
class AuthDecision {
  const AuthDecision._({required this.verdict, this.boot, this.channelState});

  final AuthVerdict verdict;
  final AuthBoot? boot;

  /// 诊断用（不显示给用户）：为什么闪退。
  final String? channelState;

  bool get allowed => verdict == AuthVerdict.allowed;

  static AuthDecision pass(AuthBoot boot, {String? state}) => AuthDecision._(
    verdict: AuthVerdict.allowed,
    boot: boot,
    channelState: state,
  );

  static AuthDecision tamper(String reason) =>
      AuthDecision._(verdict: AuthVerdict.tampered, channelState: reason);

  static AuthDecision retryable(String reason) =>
      AuthDecision._(verdict: AuthVerdict.retryable, channelState: reason);
}

/// 启动鉴权门（2026-12-12 用户令改版）。
///
/// 原签名鉴权链（仓库 feed.txt 验签 → CF hmauth → 24h 缓存）已整项
/// 移除，只留 TG 鉴权（tg_group_auth.dart）。本门只做承重启动链：
/// 包名自检 → 自身签名自检 → 解密鉴权核心拿启动密钥。
///
/// 签名自检不再比对网络帖子，而是靠核心本身：核心密钥三路派生
/// （自身 APK 签名 + TG 鉴权公钥指纹 + 三段种子分片，见 [deriveKeys]），
/// 只有官方三把发布钥各自有一份能解开的核心资产。换钥重签 / 改包名 /
/// 改删 TG 鉴权公钥常量 → 核心解不开 → 闪退。APK 安装签名钥匙不动。
///
/// TG 在不在鸿蒙群由 TgGroupAuth 管：未验证通过启动 2 分钟退出计时，
/// 内置源装载门 + 运行时多点复查。本门通过只代表「包没被改」，
/// 不代表「人已鉴权」。
///
/// 本人证书路（2026-12-17 用户令：不预设签名、未签名基础包，
/// 鉴权 ID 换成签名证书 30 万机器人分发，证书绑定 TG ID，领取
/// 用本人证书签名注入私发）：领取包由本人证书签名，自身签名既
/// 不是官方钥、也不在预设100里，核心改由云端按本人证书指纹
/// cert_fp 派生生成（格式同 gen_preset100_cores.core_blob 的
/// ZKA1 blob），base64 后随个人标识 payload v2（cert_id /
/// cert_fp / core）注入签名块。官方/预设100核心都解不开时走
/// 本人证书路：payload.cert_fp 必须等于自身签名候选之一，且
/// core 按 cert_fp 能 decryptCore 解开才放行；cert_fp 与自身
/// 签名不一致 / 无 core / 解不开仍按改包闪退。官方与预设100
/// 旧路保留，兼容已装包。
class AuthGate {
  AuthGate._();

  static final AuthGate instance = AuthGate._();

  /// 核心解锁后才有值；主界面初始化依赖它（承重，见 [requireBoot]）。
  AuthBoot? _boot;
  AuthBoot? get boot => _boot;

  /// 主界面初始化前必须拿到它。删掉鉴权调用 → 这里直接抛，界面起不来。
  AuthBoot requireBoot() {
    final boot = _boot;
    if (boot == null) {
      throw StateError('auth boot missing');
    }
    return boot;
  }

  /// 跑一次鉴权门。可注入 [probe] 便于单测（真机走默认实现）。
  Future<AuthDecision> enforce({
    Future<Map<String, dynamic>?> Function()? probe,
    bool? android,
  }) async {
    // 测试版免鉴权（身份开关 kHmysTest）：包名/签名自检休眠
    // 直接放行。正式版已整树换测试版界面（kHmysUi）但不带此
    // define，鉴权全保留照常走下面的自检（2026-12-15 用户令）。
    if (kHmysTest) {
      final boot = AuthBoot(version: 1, seed: 'hmys-test-unlocked');
      _boot = boot;
      return AuthDecision.pass(boot, state: 'hmys-test');
    }
    // 空壳版不鉴权（用户 2026-12-09 令）：直接放行，内置版不变。
    if (kShellOnly) {
      final boot = AuthBoot(version: 1, seed: 'shell-only-unlocked');
      _boot = boot;
      return AuthDecision.pass(boot, state: 'shell-only');
    }
    // 桌面/测试构建没有 Android 包签名概念，鉴权门只对 Android 壳生效。
    if (!(android ?? Platform.isAndroid)) {
      final boot = AuthBoot(version: 1, seed: 'desktop-bypass-unlocked');
      _boot = boot;
      return AuthDecision.pass(boot, state: 'non-android');
    }

    // 包信息通道首启可能未就绪/被卡顿拖慢：读不到重试三次，
    // 仍读不到判暂时不可用进错误页重试，绝不按改包闪退。
    Map<String, dynamic>? info;
    for (var attempt = 0; attempt < 3; attempt++) {
      info = await (probe ?? _probePackage)();
      if (info != null && '${info['packageName'] ?? ''}'.isNotEmpty) break;
      info = null;
      if (attempt < 2) {
        await Future<void>.delayed(Duration(milliseconds: 300 * (attempt + 1)));
      }
    }
    if (info == null) {
      return AuthDecision.retryable('probe-unavailable');
    }
    final packageName = '${info['packageName'] ?? ''}';
    if (packageName != kAuthOfficialPackage &&
        packageName != kAuth2027Package) {
      return AuthDecision.tamper('package:$packageName');
    }
    // 签名轮换包：不同 API 读到的当前签名者不同（API 33+ 新钥、
    // 以下旧钥），原生把 lineage 历史一并回传，逐个试解核心，
    // 任一官方钥命中即放行；全不命中才是改包。
    final candidates = <String>{
      '${info['signature'] ?? ''}'.toLowerCase(),
      if (info['signatures'] is List)
        for (final sig in info['signatures'] as List) '$sig'.toLowerCase(),
    }.where((sig) => RegExp(r'^[0-9a-f]{64}$').hasMatch(sig)).toList();
    if (candidates.isEmpty) {
      // 签名读数全空同属通道未就绪，不是改包证据：重试不闪退。
      // 有读数但格式全坏是真异常，仍按改包闪退。
      final anySig = <String>[
        '${info['signature'] ?? ''}',
        if (info['signatures'] is List)
          for (final sig in info['signatures'] as List) '$sig',
      ].any((sig) => sig.trim().isNotEmpty);
      return anySig
          ? AuthDecision.tamper('signature-malformed')
          : AuthDecision.retryable('signature-unreadable');
    }

    AuthBoot? boot;
    var state = 'ok';
    for (final selfSig in candidates) {
      boot = await _unlockCore(selfSig);
      if (boot != null) break;
    }
    if (boot == null) {
      // 官方/预设100核心都解不开：再走本人证书路（领取包由
      // 本人证书签名，核心在签名块个人标识 payload v2 里）。
      boot = await _unlockOwnCertCore(info, candidates);
      if (boot != null) state = 'own-cert';
    }
    if (boot == null) {
      // 自身签名不是官方钥/预设100/本人证书任一，或 TG 公钥
      // 常量 / 种子分片被改删——核心派生断裂，闪退。
      return AuthDecision.tamper('core-unlock-failed');
    }
    _boot = boot;
    return AuthDecision.pass(boot, state: state);
  }

  /// 立刻退出进程：不显示界面、不弹提示。
  Future<Never> killProcess() async {
    try {
      await const AppMethodChannel('fqapp/auth').invokeMethod('exit');
    } catch (_) {
      // 通道不可用时下面还有兜底。
    }
    await Future<void>.delayed(const Duration(milliseconds: 60));
    exit(0);
  }

  Future<Map<String, dynamic>?> _probePackage() async {
    try {
      final map = await const AppMethodChannel(
        'fqapp/auth',
      ).invokeMapMethod<String, dynamic>('packageInfo');
      return map;
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // 鉴权核心解密（AES-CBC + HMAC-SHA256，密钥三路派生）
  // ---------------------------------------------------------------------------

  /// TG 鉴权公钥指纹：核心派生的一路。改删 tg_auth_config.dart 的
  /// 公钥常量 → 指纹变 → 核心解不开 → App 起不来。
  static String tgPublicKeyFingerprint([String jwk = kTgAuthPublicKeyJwk]) =>
      sha256.convert(utf8.encode(jwk)).toString();

  /// 密钥 = SHA256(自身签名 + TG 公钥指纹 + 三段拼合种子)，再分
  /// enc / mac 两把。
  ///
  /// 三路缺一不可：自身签名来自 APK（换钥重签即变）、TG 公钥指纹
  /// 来自鉴权常量（删改鉴权即变）、种子散落在三个源文件里。
  /// 缺一路 → 解密失败 → 启动不了。生成脚本 tools/gen_auth_core.py
  /// 必须与这里逐字一致。
  @visibleForTesting
  static ({Uint8List enc, Uint8List mac}) deriveKeys(String selfSignature) {
    final material = sha256
        .convert(
          utf8.encode(
            '$selfSignature|${tgPublicKeyFingerprint()}|${authSeed()}',
          ),
        )
        .bytes;
    final enc = sha256.convert([...material, ...utf8.encode('|enc')]).bytes;
    final mac = sha256.convert([...material, ...utf8.encode('|mac')]).bytes;
    return (enc: Uint8List.fromList(enc), mac: Uint8List.fromList(mac));
  }

  Future<AuthBoot?> _unlockCore(String selfSig) async {
    // 按自身签名命中发布钥，去解对应的核心文件：149 起只剩
    // core_v3.bin（2026-12-18 新钥单签，旧核心已摘除）。
    // 解不开就试下一份，全部解不开才算改包。
    for (final path in kAuthCoreAssets) {
      try {
        final data = await HotAssets.load(path);
        final bytes = data.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
        final plain = decryptCore(bytes, selfSig);
        if (plain == null) continue;
        final boot = AuthBoot.parse(utf8.decode(plain));
        if (boot != null) return boot;
      } catch (_) {
        continue;
      }
    }
    // 预设100证书包：逐份试解，命中所选证书那份即放行；
    // 100 份全不命中才是真改包。
    try {
      final data = await HotAssets.load(kAuthPreset100CoreAsset);
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      for (final blob in parsePreset100Cores(bytes)) {
        final plain = decryptCore(blob, selfSig);
        if (plain == null) continue;
        final boot = AuthBoot.parse(utf8.decode(plain));
        if (boot != null) return boot;
      }
    } catch (_) {
      // 资产缺失（旧包）当没命中，官方钥路已先试过。
    }
    return null;
  }

  /// 本人证书路：读签名块个人标识 payload v2，校验 cert_fp
  /// 等于自身签名候选之一、core（base64 的 ZKA1 blob，云端按
  /// cert_fp 派生生成）能按 cert_fp 解开，才回启动配置。
  /// cert_fp 不符 / 无 core / base64 坏 / 解不开一律回 null，
  /// 由 enforce 按改包闪退——把别人的个人包核心抄进自己重签
  /// 的包，cert_fp 对不上自身签名，过不了这一关。
  ///
  /// payload 来源：probe map 带 packageAuth 字段时用它（单测
  /// 注入；带了就不再回落读文件，注入坏值即按坏值判）；没带
  /// 时真机走 readOwnPackageAuth(sourceDir) 读本机安装包。
  Future<AuthBoot?> _unlockOwnCertCore(
    Map<String, dynamic> info,
    List<String> candidates,
  ) async {
    Map<String, dynamic>? payload;
    if (info.containsKey('packageAuth')) {
      final raw = info['packageAuth'];
      if (raw is Map) {
        payload = raw.map((key, value) => MapEntry('$key', value));
      }
    } else {
      payload = await readOwnPackageAuth('${info['sourceDir'] ?? ''}');
    }
    if (payload == null) return null;
    final certFp = '${payload['cert_fp'] ?? ''}'.trim().toLowerCase();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(certFp)) return null;
    if (!candidates.contains(certFp)) return null;
    final coreText = '${payload['core'] ?? ''}'.trim();
    if (coreText.isEmpty) return null;
    final blob = _decodeBase64(coreText);
    if (blob == null) return null;
    final plain = decryptCore(blob, certFp);
    if (plain == null) return null;
    try {
      return AuthBoot.parse(utf8.decode(plain));
    } catch (_) {
      return null;
    }
  }

  /// base64 解码（容忍空白与 base64url 写法）；坏了回 null 不抛。
  static Uint8List? _decodeBase64(String text) {
    final compact = text.replaceAll(RegExp(r'\s+'), '');
    try {
      return base64Decode(compact);
    } catch (_) {
      // 再按 base64url 试：换回标准字母表并补齐 padding。
    }
    try {
      var normalized = compact.replaceAll('-', '+').replaceAll('_', '/');
      final remainder = normalized.length % 4;
      if (remainder != 0) normalized += '=' * (4 - remainder);
      return base64Decode(normalized);
    } catch (_) {
      return null;
    }
  }

  /// 解析预设100核心包：ZKP1 + count(u16be) + 每份 len(u16be)+blob。
  /// 格式不对回空表（不抛，鉴权门按未命中处理）。
  @visibleForTesting
  static List<Uint8List> parsePreset100Cores(Uint8List bytes) {
    if (bytes.length < 6 ||
        bytes[0] != 0x5a || // Z
        bytes[1] != 0x4b || // K
        bytes[2] != 0x50 || // P
        bytes[3] != 0x31) {
      // 1
      return const [];
    }
    final count = (bytes[4] << 8) | bytes[5];
    final out = <Uint8List>[];
    var off = 6;
    for (var i = 0; i < count; i++) {
      if (off + 2 > bytes.length) return const [];
      final len = (bytes[off] << 8) | bytes[off + 1];
      off += 2;
      if (len <= 0 || off + len > bytes.length) return const [];
      out.add(Uint8List.sublistView(bytes, off, off + len));
      off += len;
    }
    return out;
  }

  /// 解密核心二进制。格式：`ZKA1` + iv(16) + mac(32) + 密文。
  @visibleForTesting
  static Uint8List? decryptCore(Uint8List blob, String selfSig) {
    if (blob.length < 4 + 16 + 32 + 16) return null;
    if (blob[0] != 0x5a ||
        blob[1] != 0x4b ||
        blob[2] != 0x41 ||
        blob[3] != 0x31) {
      return null;
    }
    final iv = blob.sublist(4, 20);
    final mac = blob.sublist(20, 52);
    final ct = blob.sublist(52);
    if (ct.isEmpty || ct.length % 16 != 0) return null;

    final keys = deriveKeys(selfSig);
    final expected = Hmac(sha256, keys.mac).convert([...iv, ...ct]).bytes;
    if (!_constantTimeEquals(expected, mac)) return null;

    try {
      final cipher = pc.CBCBlockCipher(pc.AESEngine())
        ..init(
          false,
          pc.ParametersWithIV(
            pc.KeyParameter(keys.enc),
            Uint8List.fromList(iv),
          ),
        );
      final input = Uint8List.fromList(ct);
      final out = Uint8List(input.length);
      for (var offset = 0; offset < input.length; offset += 16) {
        cipher.processBlock(input, offset, out, offset);
      }
      return Uint8List.fromList(_pkcs7Unpad(out));
    } catch (_) {
      return null;
    }
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static List<int> _pkcs7Unpad(Uint8List data) {
    if (data.isEmpty) return const [];
    final pad = data.last;
    if (pad < 1 || pad > 16 || pad > data.length) return const [];
    for (var i = data.length - pad; i < data.length; i++) {
      if (data[i] != pad) return const [];
    }
    return data.sublist(0, data.length - pad);
  }

  /// 测试用：重置已解锁状态。
  @visibleForTesting
  void resetBootForTest() => _boot = null;
}
