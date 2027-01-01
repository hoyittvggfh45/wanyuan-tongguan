import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/auth/auth_gate.dart';
import 'package:fqapp/auth/tg_auth_config.dart';
import 'package:pointycastle/export.dart' as pc;

/// 2026-12-18 新钥 hongmeng-release-20261218：149 起单签，
/// core_v3.bin 按这把钥生成，旧核心已摘除、不覆盖安装。
const newSig =
    '1c362b1b0d57048902c003f7c40a1b2dbc5f96b6b85a440b7edd77014bb4ba01';

/// 云端发布钥（CN=Hongmeng Tomato）：旧 core.bin 按这把钥生成，
/// 149 已摘除，只作旧钥解不开新核心的反例。
const cloudSig =
    '0e8a277963a0f4955b630c0949dff0bb84c15c9cb55b265331b9eae1e631415b';

/// 本地构建钥（CN=Hmtomato）：core_local.bin 按这把钥生成。
const localSig =
    'b32c4f7af924c3c974fdaa109d7b5b8796907313f0b2c7a0f8f731c10743a290';

/// 12.85 钥：core_1285.bin 按这把钥生成，2026-12-15 轮换旧钥。
const rotationSig =
    '125853244920f7ae668c78858530c306cfc1e5e75dde9a69be60033da9ba8125';

/// 2026-12-15 轮换新钥：core_v2.bin 按这把钥生成，lineage 双签
/// v3.1 段（API 33+ 当前签名者），覆盖装旧版数据不丢。
const rotationV2Sig =
    'a3444e93cc3e672e3beb03a050f5fa9193587135943e259644f5bd7ebd10ebf5';

/// 预设100证书第088张指纹（2026-12-17 用户令机器人预设100
/// 签名证书）：core_preset100.bin 内有其对应核心。
const preset88Sig =
    '983fd56379816924b555d622303810349704aa5ef2f0840f96b037ee5d62bb9c';

/// 本人证书指纹（30 万池里某张，测试虚构）：既不是官方钥、也
/// 不在预设100里，官方/预设核心都解不开，只能走本人证书路。
final ownCertSig = 'c' * 64;

/// 照云端 gen_preset100_cores.core_blob 同格式造一份按 [sig]
/// 派生的 ZKA1 核心并 base64：明文 {"v":1,"seed":…}、PKCS7、
/// AES-CBC 加密、HMAC-SHA256(iv+ct)。seed 内容鉴权门只验长度，
/// 这里用定值即可（真包 seed 由云端按种子派生）。
String makeOwnCoreBase64(String sig) {
  final plain = utf8.encode(jsonEncode({'v': 1, 'seed': 'b' * 64}));
  final pad = 16 - plain.length % 16;
  final padded = Uint8List.fromList([...plain, ...List.filled(pad, pad)]);
  final iv = Uint8List.fromList(List.generate(16, (i) => i + 1));
  final keys = AuthGate.deriveKeys(sig);
  final cipher = pc.CBCBlockCipher(pc.AESEngine())
    ..init(true, pc.ParametersWithIV(pc.KeyParameter(keys.enc), iv));
  final ct = Uint8List(padded.length);
  for (var offset = 0; offset < padded.length; offset += 16) {
    cipher.processBlock(padded, offset, ct, offset);
  }
  final mac = Hmac(sha256, keys.mac).convert([...iv, ...ct]).bytes;
  return base64Encode([...utf8.encode('ZKA1'), ...iv, ...mac, ...ct]);
}

void main() {
  setUp(() => AuthGate.instance.resetBootForTest());

  group('鉴权门判定（原 feed 签名链已移除，只剩承重启动链）', () {
    Future<AuthDecision> run({
      String packageName = kAuthOfficialPackage,
      String selfSig = newSig,
    }) {
      return AuthGate.instance.enforce(
        probe: () async => {'packageName': packageName, 'signature': selfSig},
        android: true,
      );
    }

    test('官方签名（2026-12-18 新钥）→ 放行并解锁核心，启动链不断', () async {
      final decision = await run();
      expect(decision.verdict, AuthVerdict.allowed);
      expect(decision.boot, isNotNull);
      expect(AuthGate.instance.requireBoot().seed.length, 64);
    });

    test('探针读不到/签名为空 → 暂时不可用重试，不按改包闪退', () async {
      var calls = 0;
      final decision = await AuthGate.instance.enforce(
        probe: () async {
          calls++;
          return null;
        },
        android: true,
      );
      expect(decision.verdict, AuthVerdict.retryable);
      expect(calls, 3);
      AuthGate.instance.resetBootForTest();
      final emptySig = await AuthGate.instance.enforce(
        probe: () async => {'packageName': kAuthOfficialPackage, 'signature': ''},
        android: true,
      );
      expect(emptySig.verdict, AuthVerdict.retryable);
    });

    test('探针先失败后成功 → 放行不闪退', () async {
      var calls = 0;
      final decision = await AuthGate.instance.enforce(
        probe: () async {
          calls++;
          if (calls < 3) return null;
          return {'packageName': kAuthOfficialPackage, 'signature': newSig};
        },
        android: true,
      );
      expect(decision.allowed, isTrue);
    });

    test('旧钥（12.85/20261215 轮换钥）→ 核心已摘，解不开闪退', () async {
      expect((await run(selfSig: rotationSig)).verdict, AuthVerdict.tampered);
      AuthGate.instance.resetBootForTest();
      expect((await run(selfSig: rotationV2Sig)).verdict, AuthVerdict.tampered);
    });

    test('lineage 历史多签名逐个试解：当前读数陌生、历史含官方钥 → 放行', () async {
      final decision = await AuthGate.instance.enforce(
        probe: () async => {
          'packageName': kAuthOfficialPackage,
          'signature': 'f' * 64,
          'signatures': [rotationSig, newSig],
        },
        android: true,
      );
      expect(decision.allowed, isTrue);
    });

    test('云端/本地旧钥核心已摘 → 解不开闪退', () async {
      expect((await run(selfSig: cloudSig)).verdict, AuthVerdict.tampered);
      AuthGate.instance.resetBootForTest();
      expect((await run(selfSig: localSig)).verdict, AuthVerdict.tampered);
    });

    test('预设100证书签名 → 对应核心解开放行', () async {
      expect((await run(selfSig: preset88Sig)).allowed, isTrue);
    });

    test('预设100核心包解析：100份、坏格式回空', () {
      final bytes = File('assets/auth/core_preset100.bin').readAsBytesSync();
      expect(AuthGate.parsePreset100Cores(bytes).length, 100);
      expect(
        AuthGate.parsePreset100Cores(Uint8List.fromList([1, 2, 3])),
        isEmpty,
      );
    });

    // 本人证书路：probe map 带 packageAuth 注入 payload v2
    // （真机走 readOwnPackageAuth(sourceDir) 读签名块）。
    Future<AuthDecision> runOwn(
      Map<String, dynamic>? payload, {
      String? selfSig,
    }) {
      return AuthGate.instance.enforce(
        probe: () async => {
          'packageName': kAuthOfficialPackage,
          'signature': selfSig ?? ownCertSig,
          'packageAuth': payload,
        },
        android: true,
      );
    }

    Map<String, dynamic> ownPayload({
      String? certFp,
      String? core,
      bool withCore = true,
    }) => {
      'v': 2,
      'token': 'abc.def',
      'tg': 42,
      'ver': 'v2026.12.142',
      'exp': 1799999999,
      'cert_id': 123456,
      'cert_fp': certFp ?? ownCertSig,
      if (withCore) 'core': core ?? makeOwnCoreBase64(ownCertSig),
    };

    test('本人证书命中：cert_fp=自身签名且 core 解开 → 放行', () async {
      final decision = await runOwn(ownPayload());
      expect(decision.verdict, AuthVerdict.allowed);
      expect(decision.channelState, 'own-cert');
      expect(decision.boot?.seed, 'b' * 64);
      expect(AuthGate.instance.requireBoot().seed, 'b' * 64);
    });

    test('本人证书 cert_fp 与自身签名不符 → 闪退（抄别人的核心没用）', () async {
      // core 本身是真货（按 d… 证书派生、能解开），但本包是
      // c… 证书签的，cert_fp 对不上自身签名照样闪退。
      final otherSig = 'd' * 64;
      final decision = await runOwn(
        ownPayload(certFp: otherSig, core: makeOwnCoreBase64(otherSig)),
      );
      expect(decision.verdict, AuthVerdict.tampered);
      expect(decision.channelState, 'core-unlock-failed');
    });

    test('本人证书 core 损坏 → 闪退', () async {
      final blob = base64Decode(makeOwnCoreBase64(ownCertSig));
      blob[blob.length - 1] ^= 0x01; // 改一位密文，MAC 必挂
      var decision = await runOwn(ownPayload(core: base64Encode(blob)));
      expect(decision.verdict, AuthVerdict.tampered);
      // base64 本身坏掉同样闪退，不抛错。
      AuthGate.instance.resetBootForTest();
      decision = await runOwn(ownPayload(core: '!!!not-base64!!!'));
      expect(decision.verdict, AuthVerdict.tampered);
    });

    test('本人证书无 core / 无个人标识 → 闪退', () async {
      var decision = await runOwn(ownPayload(withCore: false));
      expect(decision.verdict, AuthVerdict.tampered);
      AuthGate.instance.resetBootForTest();
      decision = await runOwn(null);
      expect(decision.verdict, AuthVerdict.tampered);
    });

    test('包名不符（改包/共存版）→ 闪退', () async {
      final decision = await run(packageName: 'com.hongmeng.shijie.g');
      expect(decision.verdict, AuthVerdict.tampered);
    });

    test('2027 独立包名（共存版）→ 放行', () async {
      final decision = await run(packageName: 'com.hongmeng.shijie2027');
      expect(decision.verdict, AuthVerdict.allowed);
    });

    test('换钥重签（非官方签名）→ 核心解不开闪退', () async {
      final decision = await run(selfSig: 'f' * 64);
      expect(decision.verdict, AuthVerdict.tampered);
      expect(decision.channelState, 'core-unlock-failed');
    });

    test('签名读不到 → 闪退', () async {
      final decision = await run(selfSig: 'not-a-sig');
      expect(decision.verdict, AuthVerdict.tampered);
    });

    test('未鉴权时 requireBoot 抛（删掉鉴权调用则启动不了）', () {
      expect(() => AuthGate.instance.requireBoot(), throwsStateError);
    });
  });

  group('鉴权核心三路派生（自身签名+TG 公钥指纹+种子）', () {
    test('core_v3 只被 2027-01-01 新证书解开，旧钥全解不开', () async {
      final cases = {
        'assets/auth/core_v3.bin': newSig,
      };
      final oldSigs = [
        cloudSig,
        localSig,
        rotationSig,
        rotationV2Sig,
        '0797dd07f86d655bcd26dbf8a40c95425fed12190b20abbe92c05dbed12cb81c',
      ];
      for (final entry in cases.entries) {
        final blob = await File(entry.key).readAsBytes();
        final ok = AuthGate.decryptCore(Uint8List.fromList(blob), entry.value);
        expect(ok, isNotNull, reason: entry.key);
        final boot = AuthBoot.parse(utf8.decode(ok!));
        expect(boot, isNotNull);
        expect(boot!.seed.length, 64);
        for (final other in oldSigs) {
          expect(
            AuthGate.decryptCore(Uint8List.fromList(blob), other),
            isNull,
            reason: '${entry.key} 不该被别的钥解开',
          );
        }
      }
    });

    test('改一位密文 → MAC 校验失败', () async {
      final blob = await File('assets/auth/core_v3.bin').readAsBytes();
      final tampered = Uint8List.fromList(blob);
      tampered[tampered.length - 1] ^= 0x01;
      expect(AuthGate.decryptCore(tampered, newSig), isNull);
    });

    test('TG 公钥指纹参与派生：改公钥常量派生即变（删改鉴权核心断）', () {
      final fp = AuthGate.tgPublicKeyFingerprint();
      expect(fp.length, 64);
      expect(AuthGate.tgPublicKeyFingerprint(kTgAuthPublicKeyJwk), fp);
      expect(
        AuthGate.tgPublicKeyFingerprint(
          '{"kty":"EC","crv":"P-256","x":"a","y":"b"}',
        ),
        isNot(fp),
      );
      final keys = AuthGate.deriveKeys(rotationSig);
      expect(keys.enc.length, 32);
      expect(keys.mac.length, 32);
      expect(keys.enc, isNot(keys.mac));
    });
  });

  group('原签名鉴权链移除核对', () {
    test('auth/feed.txt 与 hmauth Worker 已删，代码无 feed 引用', () async {
      expect(await File('auth/feed.txt').exists(), isFalse);
      expect(await Directory('tools/auth_cf_worker').exists(), isFalse);
      final gate = await File('lib/auth/auth_gate.dart').readAsString();
      expect(gate.contains('hmauth.ystv.top'), isFalse);
      expect(gate.contains('feed.txt'), isTrue); // 仅注释说明已移除
      expect(gate.contains('kAuthFeed'), isFalse);
    });
  });
}
