// 壳加密加固单测（2026-12-18 A 档 + B 精简版）：容器往返、
// 双读明文直通、篡改/purpose 错解不开、字符串解码值不变、
// 软检测打分、加密补丁条目解析与签名原文、旧明文条目兼容。
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/auth/tg_auth_config.dart';
import 'package:fqapp/security/hardening.dart';
import 'package:fqapp/services/hot_update.dart';

class _FakeBundle extends CachingAssetBundle {
  _FakeBundle(this.assets);
  final Map<String, List<int>> assets;

  @override
  Future<ByteData> load(String key) async {
    final bytes = assets[key];
    if (bytes == null) throw FlutterError('no asset $key');
    return ByteData.sublistView(Uint8List.fromList(bytes));
  }
}

void main() {
  group('HMENC1 容器', () {
    test('加密解密往返一致，keyId 对齐', () {
      final plain = utf8.encode('{"stations":[1,2,3]} 站点名单');
      final enc = HmEnc.encrypt(plain, purpose: 'assets/x.json');
      expect(HmEnc.isContainer(enc), isTrue);
      expect(HmEnc.containerKeyId(enc), kHmKeyId);
      expect(
        HmEnc.decrypt(enc, purpose: 'assets/x.json'),
        orderedEquals(plain),
      );
    });

    test('purpose 不对解不开（容器挪作他用）', () {
      final enc = HmEnc.encrypt(
        utf8.encode('secret'),
        purpose: 'assets/a.json',
      );
      expect(HmEnc.decrypt(enc, purpose: 'assets/b.json'), isNull);
    });

    test('篡改一字节解不开，不抛错', () {
      final enc = HmEnc.encrypt(
        utf8.encode('hello hardening'),
        purpose: 'p',
      );
      final tampered = Uint8List.fromList(enc);
      tampered[tampered.length - 20] ^= 0xff;
      expect(HmEnc.decrypt(tampered, purpose: 'p'), isNull);
    });

    test('双读：明文原样直通', () {
      final plain = utf8.encode('plain asset');
      expect(
        HmEnc.maybeDecrypt(plain, purpose: 'p'),
        orderedEquals(plain),
      );
      expect(HmEnc.isContainer(plain), isFalse);
    });

    test('Node 脚本加密的容器 Dart 能解（跨语言格式钉死）', () {
      // scripts/hardening/hmenc.mjs encrypt 明文
      // 'cross-lang-fixture-123' purpose='test-purpose' 的产物。
      final enc = base64Decode(
        'SE1FTkMxAAABFJ+VlaLn1HAOWRGxTeairc6V2XRfPhuexy8+'
        'h2vlyYCaPhxYWxlU0TqW5kdiRuU5ua1cGtLtK86YOw==',
      );
      expect(
        utf8.decode(HmEnc.decrypt(enc, purpose: 'test-purpose')!),
        'cross-lang-fixture-123',
      );
    });

    test('分片重组密钥稳定（同步/异步同值）', () async {
      final sync = HmEnc.masterKeySync();
      final async = await HmEnc.masterKey();
      expect(async, orderedEquals(sync));
      expect(sync.length, 32);
    });
  });

  group('资产双读装载', () {
    test('有 .hmenc 先解密', () async {
      final enc = HmEnc.encrypt(
        utf8.encode('{"ok":true}'),
        purpose: 'assets/site_library/roster.json',
      );
      final bundle = _FakeBundle({
        'assets/site_library/roster.json.hmenc': enc,
        'assets/site_library/roster.json': utf8.encode('{"ok":false}'),
      });
      final text = await HardeningAssets.loadString(
        'assets/site_library/roster.json',
        bundle: bundle,
      );
      expect(text, '{"ok":true}');
    });

    test('无 .hmenc 回落明文（旧包兼容）', () async {
      final bundle = _FakeBundle({
        'assets/site_library/roster.json': utf8.encode('{"plain":1}'),
      });
      final text = await HardeningAssets.loadString(
        'assets/site_library/roster.json',
        bundle: bundle,
      );
      expect(text, '{"plain":1}');
    });

    test('大容器走隔离线程解密往返一致（149卡死修复）', () async {
      final plain = Uint8List.fromList(
        List<int>.generate(300 * 1024, (i) => i % 251),
      );
      final enc = HmEnc.encrypt(
        plain,
        purpose: 'assets/site_library/site_library.sql.gz',
      );
      expect(enc.length, greaterThan(HardeningAssets.isolateDecryptThreshold));
      final bundle = _FakeBundle({
        'assets/site_library/site_library.sql.gz.hmenc': enc,
      });
      final data = await HardeningAssets.loadBytes(
        'assets/site_library/site_library.sql.gz',
        bundle: bundle,
      );
      final out = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      expect(out, orderedEquals(plain));
    });

    test('.hmenc 坏了回落明文不硬崩', () async {
      final bundle = _FakeBundle({
        'assets/site_library/roster.json.hmenc': List<int>.filled(80, 7),
        'assets/site_library/roster.json': utf8.encode('{"plain":2}'),
      });
      final text = await HardeningAssets.loadString(
        'assets/site_library/roster.json',
        bundle: bundle,
      );
      expect(text, '{"plain":2}');
    });
  });

  group('字符串加密', () {
    test('鉴权地址解出值与旧常量逐字相同', () {
      expect(kTgAuthServerUrl, 'https://hongmeng-tg-auth.vercel.app');
      expect(kTgAuthServerUrls, <String>[
        'https://hongmeng-tg-auth.vercel.app',
        'https://tgauth.ystv.top',
      ]);
      expect(kTgAuthBotUsername, '@minsaav_bot');
      expect(kAuthIdHashSalt, 'hongmeng-reg-id-v1:');
      expect(
        kAuthIdHashesUrl,
        'https://raw.githubusercontent.com/hoyittvggfh45/'
        'fanren-apk-plugins/main/auth_id_hashes.json',
      );
    });

    test('热补丁清单/信号地址解出值不变', () {
      expect(
        RepoHotUpdateGateway.manifestUrls.first,
        'https://raw.githubusercontent.com/hoyittvggfh45/'
        'fanren-apk-plugins/main/hotpatch/manifest.json',
      );
      expect(
        RepoHotUpdateGateway.signalUrls.first,
        'https://raw.githubusercontent.com/hoyittvggfh45/'
        'fanren-apk-plugins/main/hotpatch/latest.json',
      );
      expect(RepoHotUpdateGateway.manifestUrls.length, 4);
      expect(RepoHotUpdateGateway.signalUrls.length, 4);
    });
  });

  group('软检测与完整性', () {
    test('无信号零分，frida+调试高分但只打分', () {
      expect(hardeningRiskScore(const {}), 0);
      expect(
        hardeningRiskScore(const {'frida': true, 'debugger': true}),
        70,
      );
      expect(hardeningRiskScore(const {'root': true}), 15);
      expect(hardeningRiskScore(const {'tracerPid': 123}), 30);
    });

    test('B 档 libapp 加密存放默认关', () {
      expect(kLibAppEncryptedStorageEnabled, isFalse);
    });
  });

  group('热补丁加密条目', () {
    HotPatchEntry entry({String enc = '', String sig = ''}) => HotPatchEntry(
      flavor: 'auth',
      baseVersionCode: 202612149,
      patch: 1,
      flutterVersion: '3.50.0',
      urls: const [
        'https://github.com/hoyittvggfh45/fanren-apk-plugins/'
            'releases/download/hotpatch-auth-202612149-1/libapp.so.hmenc',
      ],
      sha256: 'a' * 64,
      size: 100,
      notes: '加密补丁',
      sig: sig,
      enc: enc,
      plainSha256: enc.isEmpty ? '' : 'b' * 64,
      plainSize: enc.isEmpty ? 0 : 90,
    );

    test('fromJson 解析 enc 字段，旧条目无 enc 照常', () {
      final parsed = HotPatchEntry.fromJson(<String, Object?>{
        'flavor': 'auth',
        'baseVersionCode': 202612149,
        'patch': 1,
        'flutter': '3.50.0',
        'url': 'https://github.com/hoyittvggfh45/fanren-apk-plugins/x',
        'sha256': 'A' * 64,
        'size': 100,
        'enc': 'hmenc1',
        'plainSha256': 'B' * 64,
        'plainSize': 90,
      });
      expect(parsed, isNotNull);
      expect(parsed!.encrypted, isTrue);
      expect(parsed.plainSha256, 'b' * 64);
      expect(parsed.plainSize, 90);

      final legacy = HotPatchEntry.fromJson(<String, Object?>{
        'flavor': 'auth',
        'baseVersionCode': 202612148,
        'patch': 9,
        'flutter': '3.50.0',
        'url': 'https://github.com/hoyittvggfh45/fanren-apk-plugins/x',
        'sha256': 'a' * 64,
        'size': 100,
      });
      expect(legacy!.encrypted, isFalse);
    });

    test('v2 签名原文带 enc 组字段', () {
      final canonical = hotPatchEntryCanonicalV2(entry(enc: 'hmenc1'));
      expect(canonical, startsWith('hotpatch-v2\n'));
      expect(canonical, contains('\nhmenc1\n${'b' * 64}\n90'));
    });

    test('加密条目无签名不放行（防降级），旧豁免不变', () {
      expect(verifyHotPatchEntry(entry(enc: 'hmenc1')), isFalse);
      expect(
        verifyHotPatchEntry(
          const HotPatchEntry(
            flavor: 'auth',
            baseVersionCode: kHotPatchUnsignedBase,
            patch: kHotPatchUnsignedMaxPatch,
            flutterVersion: '3.50.0',
            urls: <String>['https://github.com/x'],
            sha256: 'abc',
            size: 1,
          ),
        ),
        isTrue,
      );
    });

    test('补丁容器 purpose 与发布脚本同口径往返', () {
      final plain = List<int>.generate(200, (i) => i % 256);
      final enc = HmEnc.encrypt(plain, purpose: 'hotpatch-libapp');
      expect(
        HmEnc.decrypt(enc, purpose: 'hotpatch-libapp'),
        orderedEquals(plain),
      );
    });
  });
}
