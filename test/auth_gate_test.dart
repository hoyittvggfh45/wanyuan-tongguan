import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/auth/auth_gate.dart';
import 'package:fqapp/auth/tg_auth_config.dart';

/// 云端发布钥（CN=Hongmeng Tomato）：core.bin 按这把钥生成。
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

void main() {
  setUp(() => AuthGate.instance.resetBootForTest());

  group('鉴权门判定（原 feed 签名链已移除，只剩承重启动链）', () {
    Future<AuthDecision> run({
      String packageName = kAuthOfficialPackage,
      String selfSig = rotationSig,
    }) {
      return AuthGate.instance.enforce(
        probe: () async => {'packageName': packageName, 'signature': selfSig},
        android: true,
      );
    }

    test('官方签名（新钥）→ 放行并解锁核心，启动链不断', () async {
      final decision = await run();
      expect(decision.verdict, AuthVerdict.allowed);
      expect(decision.boot, isNotNull);
      expect(AuthGate.instance.requireBoot().seed.length, 64);
    });

    test('轮换新钥（v3.1 当前签名者）→ 放行', () async {
      expect((await run(selfSig: rotationV2Sig)).allowed, isTrue);
    });

    test('lineage 历史多签名逐个试解：当前读数陌生、历史含官方钥 → 放行', () async {
      final decision = await AuthGate.instance.enforce(
        probe: () async => {
          'packageName': kAuthOfficialPackage,
          'signature': 'f' * 64,
          'signatures': [rotationSig, rotationV2Sig],
        },
        android: true,
      );
      expect(decision.allowed, isTrue);
    });

    test('云端/本地钥各解各的核心 → 放行', () async {
      expect((await run(selfSig: cloudSig)).allowed, isTrue);
      AuthGate.instance.resetBootForTest();
      expect((await run(selfSig: localSig)).allowed, isTrue);
    });

    test('预设100证书签名 → 对应核心解开放行', () async {
      expect((await run(selfSig: preset88Sig)).allowed, isTrue);
    });

    test('预设100核心包解析：100份、坏格式回空', () {
      final bytes = File('assets/auth/core_preset100.bin').readAsBytesSync();
      expect(AuthGate.parsePreset100Cores(bytes).length, 100);
      expect(AuthGate.parsePreset100Cores(Uint8List.fromList([1, 2, 3])),
          isEmpty);
    });

    test('包名不符（改包/共存版）→ 闪退', () async {
      final decision = await run(packageName: 'com.hongmeng.shijie.g');
      expect(decision.verdict, AuthVerdict.tampered);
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
    test('四份核心各被对应签名解开，交叉解不开', () async {
      final cases = {
        'assets/auth/core.bin': cloudSig,
        'assets/auth/core_1285.bin': rotationSig,
        'assets/auth/core_v2.bin': rotationV2Sig,
        'assets/auth/core_local.bin': localSig,
      };
      for (final entry in cases.entries) {
        final blob = await File(entry.key).readAsBytes();
        final ok = AuthGate.decryptCore(Uint8List.fromList(blob), entry.value);
        expect(ok, isNotNull, reason: entry.key);
        final boot = AuthBoot.parse(utf8.decode(ok!));
        expect(boot, isNotNull);
        expect(boot!.seed.length, 64);
        for (final other in cases.values.where((s) => s != entry.value)) {
          expect(
            AuthGate.decryptCore(Uint8List.fromList(blob), other),
            isNull,
            reason: '${entry.key} 不该被别的钥解开',
          );
        }
      }
    });

    test('改一位密文 → MAC 校验失败', () async {
      final blob = await File('assets/auth/core_1285.bin').readAsBytes();
      final tampered = Uint8List.fromList(blob);
      tampered[tampered.length - 1] ^= 0x01;
      expect(AuthGate.decryptCore(tampered, rotationSig), isNull);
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
