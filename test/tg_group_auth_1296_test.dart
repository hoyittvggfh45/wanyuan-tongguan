import 'dart:async';
import 'dart:io' show sleep;
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/auth/auth_gate.dart';
import 'package:fqapp/auth/tg_group_auth.dart';
import 'package:fqapp/auth/tg_group_auth_page.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:shared_preferences/shared_preferences.dart';

String b64url(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

Uint8List bigIntBytes(BigInt v, int len) {
  final hex = v.toRadixString(16).padLeft(len * 2, '0');
  return Uint8List.fromList([
    for (var i = 0; i < len; i++)
      int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16),
  ]);
}

/// 测试密钥对：模拟 Worker 签凭证（真机公钥在 tg_auth_config）。
class TestSigner {
  TestSigner() {
    final params = pc.ECDomainParameters('prime256v1');
    final keyGen = pc.ECKeyGenerator()
      ..init(
        pc.ParametersWithRandom(
          pc.ECKeyGeneratorParameters(params),
          pc.FortunaRandom()..seed(
            pc.KeyParameter(
              Uint8List.fromList(List.generate(32, (i) => i + 7)),
            ),
          ),
        ),
      );
    final pair = keyGen.generateKeyPair();
    _priv = pair.privateKey as pc.ECPrivateKey;
    final pub = pair.publicKey as pc.ECPublicKey;
    publicJwk = jsonEncode({
      'kty': 'EC',
      'crv': 'P-256',
      'x': b64url(bigIntBytes(pub.Q!.x!.toBigInteger()!, 32)),
      'y': b64url(bigIntBytes(pub.Q!.y!.toBigInteger()!, 32)),
    });
  }

  late final pc.ECPrivateKey _priv;
  late final String publicJwk;
  final Uint8List sourceKey = Uint8List.fromList(
    List.generate(32, (i) => i * 3 + 1),
  );

  String credential({
    required String deviceId,
    int tgId = 42,
    int? exp,
    String? keyFp,
  }) {
    final body = b64url(
      utf8.encode(
        jsonEncode({
          'tg_id': tgId,
          'device_id': deviceId,
          'exp':
              exp ?? DateTime.now().millisecondsSinceEpoch ~/ 1000 + 24 * 3600,
          'key_fp': keyFp ?? TgGroupAuth.keyFingerprint(sourceKey),
        }),
      ),
    );
    final signer = pc.ECDSASigner(pc.SHA256Digest())
      ..init(
        true,
        pc.ParametersWithRandom(
          pc.PrivateKeyParameter(_priv),
          pc.FortunaRandom()..seed(
            pc.KeyParameter(
              Uint8List.fromList(List.generate(32, (i) => i + 3)),
            ),
          ),
        ),
      );
    final sig =
        signer.generateSignature(Uint8List.fromList(utf8.encode(body)))
            as pc.ECSignature;
    return '$body.${b64url([...bigIntBytes(sig.r, 32), ...bigIntBytes(sig.s, 32)])}';
  }

  Map<String, dynamic> unlockResponse(String deviceId) => {
    'in_group': true,
    'tg_id': 42,
    'credential': credential(deviceId: deviceId),
    'source_key': base64Encode(sourceKey),
  };
}

void main() {
  hashAuthTests();
  activationTests();
  updatePromptTests();
  TestWidgetsFlutterBinding.ensureInitialized();
  final auth = TgGroupAuth.instance;
  late TestSigner signer;

  setUp(() async {
    signer = TestSigner();
    SharedPreferences.setMockInitialValues({});
    TgGroupAuthPage.resetAutoLaunchForTest();
    auth.resetForTest();
    AuthGate.instance.resetBootForTest();
    auth.debugEnforcedOverride = true;
    auth.debugPublicKeyJwkOverride = signer.publicJwk;
    auth.debugNegativeConfirmDelay = const Duration(milliseconds: 50);
  });
  tearDown(() => auth.resetForTest());

  test('三处常量已填（服务器/公钥/机器人）', () {
    expect(kTgAuthServerUrl, 'https://hongmeng-tg-auth.vercel.app');
    expect(kTgAuthServerUrls.first, 'https://hongmeng-tg-auth.vercel.app');
    expect(kTgAuthServerUrls.last, 'https://tgauth.ystv.top');
    expect(kTgAuthBotUsername, '@minsaav_bot');
    final jwk = jsonDecode(kTgAuthPublicKeyJwk) as Map<String, dynamic>;
    expect(jwk['crv'], 'P-256');
    expect(auth.configured, isTrue);
    expect(kTgAuthVerifyWindow, const Duration(minutes: 2));
  });

  test('凭证验签：Worker 同格式通过、篡改拒绝', () async {
    final device = await auth.deviceId();
    final cred = signer.credential(deviceId: device);
    final payload = TgGroupAuth.verifyCredential(cred, signer.publicJwk);
    expect(payload?['tg_id'], 42);
    final tampered = b64url(utf8.encode(jsonEncode({'tg_id': 43})));
    expect(
      TgGroupAuth.verifyCredential(
        '$tampered.${cred.split('.')[1]}',
        signer.publicJwk,
      ),
      isNull,
    );
    expect(TgGroupAuth.verifyCredential('garbage', signer.publicJwk), isNull);
  });

  test('填注册 ID claim 成功 → 解锁；无效 ID 给中文原因', () async {
    final device = await auth.deviceId();
    auth.debugPostOverride = (path, body) async {
      expect(path, '/bind/claim');
      expect(body['device_id'], device);
      if (body['reg_id'] == 'ABCDEFGHJK') return signer.unlockResponse(device);
      return {'in_group': false, 'reason': 'invalid_reg'};
    };
    final bad = await auth.claimRegId('zzzzzzzzzz');
    expect(bad.ok, isFalse);
    expect(bad.message, contains('不存在'));
    expect(auth.state.value, isNot(TgAuthState.unlocked));

    // 整段粘贴/空格连字符自动提取。
    expect(TgGroupAuth.extractRegId('你的注册 ID：abcd-efgh jk 请填'), 'ABCDEFGHJK');
    final ok = await auth.claimRegId(' abcdefghjk ');
    expect(ok.ok, isTrue);
    expect(auth.state.value, TgAuthState.unlocked);
    expect(auth.builtinLocked, isFalse);
    expect(auth.sourceKey, signer.sourceKey);
  });

  test('机器人发的码凭证验不过：明示原因不只报校验失败', () async {
    final device = await auth.deviceId();
    // 签名不过（老版本壳不认新签发钥的等价场景）：篡改凭证。
    auth.debugPostOverride = (path, body) async {
      final res = signer.unlockResponse(device);
      res['credential'] = '${res['credential']}x';
      return res;
    };
    final badSig = await auth.claimRegId('ABCDEFGHJK');
    expect(badSig.ok, isFalse);
    expect(badSig.message, contains('装最新版'));
    expect(badSig.message, contains('不用重新要码'));
    // 过期码：明示 24 小时有效、重新要码。
    auth.debugPostOverride = (path, body) async => {
      'in_group': false,
      'reason': 'expired_reg',
    };
    final expired = await auth.claimRegId('ABCDEFGHJK');
    expect(expired.ok, isFalse);
    expect(expired.message, contains('已过期'));
    expect(expired.message, contains('24 小时'));
  });

  test('覆盖安装同样鉴权：旧版数据保留、无鉴权凭证 → 未绑定验证页', () async {
    // 覆盖装保留 SharedPreferences 旧数据，但 12.95 没有 TG
    // 鉴权凭证键——不因覆盖装跳过，首启必走验证。
    SharedPreferences.setMockInitialValues({
      'some_old_setting': 'kept',
      'fxp_market_cache_v1': '{}',
    });
    auth.debugPostOverride = (path, body) async => {
      'in_group': false,
      'reason': 'unbound',
    };
    await auth.ensureStartupState();
    expect(auth.state.value, TgAuthState.unbound);
    expect(auth.builtinLocked, isTrue);
  });

  test('重装无缓存凭证：启动自动取回云端绑定免手动输ID', () async {
    final device = await auth.deviceId();
    var checkCalls = 0;
    auth.debugPostOverride = (path, body) async {
      expect(path, '/check');
      checkCalls++;
      return {
        ...signer.unlockResponse(device),
        'activation_id': 'ABCDEFGHJK',
      };
    };
    await auth.ensureStartupState();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(checkCalls, 1);
    expect(auth.state.value, TgAuthState.unlocked);
    expect(auth.activationId.value, 'ABCDEFGHJK');
  });

  test('2 分钟倒计时：未验证到期退出，验证通过取消', () async {
    var expired = 0;
    auth.armExitDeadline(
      onExpire: () => expired++,
      window: const Duration(milliseconds: 600),
    );
    auth.debugPostOverride = (path, body) async => {
      'in_group': false,
      'reason': 'unbound',
    };
    await auth.ensureStartupState();
    expect(auth.state.value, TgAuthState.unbound);
    expect(auth.remainingSeconds.value, isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(expired, 1);
    expect(auth.remainingSeconds.value, isNull);
  });

  test('倒计时内验证通过 → 取消计时不退出', () async {
    var expired = 0;
    final device = await auth.deviceId();
    auth.armExitDeadline(
      onExpire: () => expired++,
      window: const Duration(milliseconds: 600),
    );
    auth.debugPostOverride = (path, body) async {
      if (path == '/bind/claim') return signer.unlockResponse(device);
      return {'in_group': false, 'reason': 'unbound'};
    };
    await auth.ensureStartupState();
    expect(auth.remainingSeconds.value, isNotNull);
    final ok = await auth.claimRegId('ABCDEFGHJK');
    expect(ok.ok, isTrue);
    expect(auth.remainingSeconds.value, isNull);
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(expired, 0);
  });

  test('无有效凭证断网不宽限：过期凭证启动即未验证+倒计时', () async {
    final device = await auth.deviceId();
    final expiredCred = signer.credential(
      deviceId: device,
      exp: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 60,
    );
    SharedPreferences.setMockInitialValues({
      'tg_auth_device_id_v1': device,
      'tg_auth_credential_v1': expiredCred,
      'tg_auth_source_key_v1': base64Encode(signer.sourceKey),
      'tg_auth_tg_id_v1': '42',
    });
    auth.debugPostOverride = (path, body) async => null; // 断网/429
    var expired = 0;
    auth.armExitDeadline(
      onExpire: () => expired++,
      window: const Duration(milliseconds: 500),
    );
    await auth.ensureStartupState();
    expect(auth.state.value, TgAuthState.locked);
    expect(auth.builtinLocked, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(expired, 1);
  });

  test('有效凭证启动直进：断网也解锁免退出', () async {
    final device = await auth.deviceId();
    SharedPreferences.setMockInitialValues({
      'tg_auth_device_id_v1': device,
      'tg_auth_credential_v1': signer.credential(deviceId: device),
      'tg_auth_source_key_v1': base64Encode(signer.sourceKey),
      'tg_auth_tg_id_v1': '42',
    });
    auth.debugPostOverride = (path, body) async => null; // 断网
    var expired = 0;
    auth.armExitDeadline(
      onExpire: () => expired++,
      window: const Duration(milliseconds: 400),
    );
    await auth.ensureStartupState();
    expect(auth.state.value, TgAuthState.unlocked);
    expect(auth.remainingSeconds.value, isNull);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(expired, 0);
  });

  test('运行时触发：凭证被篡改/密钥指纹对不上 → guard 锁死', () async {
    final device = await auth.deviceId();
    auth.debugPostOverride = (path, body) async {
      if (path == '/bind/claim') {
        return {
          'in_group': true,
          'tg_id': 42,
          // key_fp 与下发密钥对不上：伪造一侧
          'credential': signer.credential(deviceId: device, keyFp: '0' * 16),
          'source_key': base64Encode(signer.sourceKey),
        };
      }
      return {'in_group': false, 'reason': 'unbound'};
    };
    final result = await auth.claimRegId('ABCDEFGHJK');
    expect(result.ok, isFalse);
    expect(auth.state.value, isNot(TgAuthState.unlocked));
    expect(await auth.guardRuntime('playback'), isFalse);
    expect(auth.runtimeKey(), isNull);
  });

  test('运行时触发：解锁后 guard 通过，runtimeKey 三路派生非空', () async {
    final device = await auth.deviceId();
    // 核心 boot 先解锁（承重链），runtimeKey 才派生得出来。
    await AuthGate.instance.enforce(
      probe: () async => {
        'packageName': kAuthOfficialPackage,
        'signature':
            '0797dd07f86d655bcd26dbf8a40c95425fed12190b20abbe92c05dbed12cb81c', // 2026-12-18 新钥，core_v3,
      },
      android: true,
    );
    auth.debugPostOverride = (path, body) async =>
        signer.unlockResponse(device);
    await auth.claimRegId('ABCDEFGHJK');
    expect(await auth.guardRuntime('builtin'), isTrue);
    expect(await auth.guardRuntime('playback'), isTrue);
    expect(await auth.guardRuntime('periodic'), isTrue);
    final key = auth.runtimeKey();
    expect(key, isNotNull);
    expect(key!.length, 32);
    // 派生确定性：同输入同输出，且不等于下发密钥本身。
    expect(auth.runtimeKey(), key);
    expect(key, isNot(signer.sourceKey));
    expect(sha256.convert(key).toString().length, 64);
  });

  test('服务器明确不在群 → 二次确认后锁并清缓存（单次阴性不弹页）', () async {
    final device = await auth.deviceId();
    var inGroup = true;
    auth.debugPostOverride = (path, body) async => inGroup
        ? signer.unlockResponse(device)
        : {'in_group': false, 'reason': 'not_member', 'tg_id': 42};
    await auth.claimRegId('ABCDEFGHJK');
    expect(auth.state.value, TgAuthState.unlocked);
    inGroup = false;
    // 单次阴性（KV 读滞后/读副本未传播的等价场景）：凭证还
    // 有效不锁不弹鉴权页，自动排一轮确认复查。
    await auth.checkNow();
    expect(auth.state.value, TgAuthState.unlocked);
    expect(auth.sourceKey, isNotNull);
    // 连续第二次阴性确认真不在群：锁并清缓存。
    await auth.checkNow();
    expect(auth.state.value, TgAuthState.locked);
    expect(auth.sourceKey, isNull);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('tg_auth_credential_v1'), isNull);
  });

  test('验证后复查误报未绑定：确认轮认绑定不反复弹鉴权页', () async {
    final device = await auth.deviceId();
    var boundVisible = true;
    auth.debugPostOverride = (path, body) async => boundVisible
        ? signer.unlockResponse(device)
        : {'in_group': false, 'reason': 'unbound'};
    await auth.claimRegId('ABCDEFGHJK');
    expect(auth.state.value, TgAuthState.unlocked);
    boundVisible = false; // 绑定刚写、读副本还没传播到。
    await auth.checkNow();
    expect(auth.state.value, TgAuthState.unlocked);
    boundVisible = true; // 确认轮读到绑定，阴性计数清零。
    await auth.checkNow();
    expect(auth.state.value, TgAuthState.unlocked);
    boundVisible = false; // 再单次阴性仍不锁（计数已重置）。
    await auth.checkNow();
    expect(auth.state.value, TgAuthState.unlocked);
    expect(auth.sourceKey, isNotNull);
  });

  test('旧复查在途时验证通过：旧阴性结果作废不打回鉴权页', () async {
    final device = await auth.deviceId();
    final gate = Completer<void>();
    auth.debugPostOverride = (path, body) async {
      if (path == '/check') {
        await gate.future;
        return {'in_group': false, 'reason': 'unbound'};
      }
      return signer.unlockResponse(device);
    };
    auth.state.value = TgAuthState.unbound;
    final staleCheck = auth.checkNow(); // 验证页自动轮询先发。
    final ok = await auth.claimRegId('ABCDEFGHJK'); // 用户填 ID 验证好。
    expect(ok.ok, isTrue);
    expect(auth.state.value, TgAuthState.unlocked);
    gate.complete(); // 旧复查后到回未绑定：不许清新凭证。
    await staleCheck;
    expect(auth.state.value, TgAuthState.unlocked);
    expect(auth.sourceKey, isNotNull);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('tg_auth_credential_v1'), isNotNull);
  });

  test('复查回包凭证验不过/未知原因：旧凭证有效不降级反复弹页', () async {
    final device = await auth.deviceId();
    var mode = 'ok';
    auth.debugPostOverride = (path, body) async {
      if (mode == 'bad_cred') {
        final res = signer.unlockResponse(device);
        res['credential'] = '${res['credential']}x';
        return res;
      }
      if (mode == 'unknown') {
        return {'in_group': false, 'reason': 'something_new'};
      }
      return signer.unlockResponse(device);
    };
    await auth.claimRegId('ABCDEFGHJK');
    expect(auth.state.value, TgAuthState.unlocked);
    mode = 'bad_cred'; // 服务端认在群但回包验不过。
    await auth.checkNow();
    expect(auth.state.value, TgAuthState.unlocked);
    mode = 'unknown'; // 未知阴性原因按瞬时故障，不清凭证。
    await auth.checkNow();
    expect(auth.state.value, TgAuthState.unlocked);
    expect(auth.sourceKey, isNotNull);
  });

  test('一路未绑定另一路没通 → 不清凭证不锁（面板已绑定壳不弹窗）', () async {
    final device = await auth.deviceId();
    var partial = false;
    auth.debugPostOverride = (path, body) async => partial
        ? {'in_group': false, 'reason': 'unbound', '_partial': true}
        : signer.unlockResponse(device);
    await auth.claimRegId('ABCDEFGHJK');
    expect(auth.state.value, TgAuthState.unlocked);
    partial = true;
    await auth.checkNow();
    expect(auth.state.value, TgAuthState.unlocked);
    expect(auth.sourceKey, isNotNull);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('tg_auth_credential_v1'), isNotNull);
  });

  test('全手动：凭证过期启动只出鉴权页，不自动联网解锁', () async {
    final device = await auth.deviceId();
    SharedPreferences.setMockInitialValues({
      'tg_auth_device_id_v1': device,
      'tg_auth_credential_v1': signer.credential(
        deviceId: device,
        exp: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 60,
      ),
      'tg_auth_source_key_v1': base64Encode(signer.sourceKey),
      'tg_auth_tg_id_v1': '42',
    });
    final gate = Completer<void>();
    auth.debugPostOverride = (path, body) async {
      await gate.future;
      return signer.unlockResponse(device);
    };
    final seen = <TgAuthState>[];
    void listener() => seen.add(auth.state.value);
    auth.state.addListener(listener);
    // 联网认绑定挂着不回，启动定状态也不能等（录屏15秒定根）：
    // 先置锁定出鉴权页，checkNow 后台跑。
    await auth.ensureStartupState().timeout(const Duration(seconds: 2));
    expect(seen, contains(TgAuthState.locked));
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    auth.state.removeListener(listener);
    // 全手动：启动不自动 checkNow，仍锁定等用户手动验证。
    expect(auth.state.value, TgAuthState.locked);
  });

  testWidgets('全手动验证页：不轮询，点重新检查才解锁', (tester) async {
    final device = await auth.deviceId();
    var bound = false;
    var checks = 0;
    auth.debugPostOverride = (path, body) async {
      checks++;
      return bound
          ? signer.unlockResponse(device)
          : {'in_group': false, 'reason': 'unbound'};
    };
    auth.state.value = TgAuthState.unbound;
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(home: TgGroupAuthPage(launchUriOverride: (_) async => true)),
    );
    expect(find.text('还没绑定，内置源已锁定'), findsOneWidget);
    bound = true; // 面板绑好也不自动轮询。
    await tester.pump(const Duration(seconds: 6));
    await tester.pump();
    expect(checks, 0);
    expect(auth.state.value, TgAuthState.unbound);
    await tester.tap(find.text('重新检查验证状态'));
    await tester.pump();
    await tester.pump();
    expect(checks, 1);
    expect(auth.state.value, TgAuthState.unlocked);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('全手动：打开鉴权页不自动跳，手动复制ID绑定', (tester) async {
    TgGroupAuthPage.resetAutoLaunchForTest();
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    auth.debugPostOverride = (path, body) async => {
      'in_group': false,
      'reason': 'unbound',
    };
    auth.state.value = TgAuthState.unbound;
    final launched = <Uri>[];
    Future<bool> fakeLaunch(Uri uri) async {
      launched.add(uri);
      return true;
    }

    await tester.pumpWidget(
      MaterialApp(home: TgGroupAuthPage(launchUriOverride: fakeLaunch)),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    await tester.pump();
    expect(launched, isEmpty); // 打开不自动跳 TG
    expect(find.text('打开面板复制鉴权 ID'), findsOneWidget);
    expect(find.text('一键自动注册'), findsNothing);
    await tester.drag(find.byType(ListView), const Offset(0, -600));
    await tester.pump();
    expect(find.text('粘贴 ID'), findsOneWidget);
    expect(find.text('验证绑定'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('已解锁打开鉴权页不自动跳 TG', (tester) async {
    auth.state.value = TgAuthState.unlocked;
    var attempts = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: TgGroupAuthPage(
          launchUriOverride: (uri) async {
            attempts++;
            return true;
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(attempts, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('跳TG注册暂停倒计时：后台超时不误退，回前台续走到期才退', () async {
    var expired = 0;
    auth.armExitDeadline(
      onExpire: () => expired++,
      window: const Duration(milliseconds: 500),
    );
    auth.state.value = TgAuthState.unbound;
    auth.pauseCountdownForExternalAuth();
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(expired, 0);
    expect(auth.remainingSeconds.value, isNotNull);
    auth.resumeCountdownAfterExternalAuth();
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(expired, 1);
  });

  test('主线程冻结不吃倒计时：卡完不立即闪退', () async {
    var expired = 0;
    auth.armExitDeadline(
      onExpire: () => expired++,
      window: const Duration(seconds: 3),
    );
    auth.state.value = TgAuthState.unbound;
    // 同步阻塞模拟首装卡顿冻结主线程2秒（墙钟已走2秒）。
    sleep(const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 400));
    // 冻结间隙封顶1秒，3秒窗口还剩约1.6秒，不应已退出。
    expect(expired, 0);
    expect(auth.remainingSeconds.value, isNotNull);
  });

  test('TG深链优先：深链成功不走https，深链失败才兜底', () async {
    final tried = <Uri>[];
    final ok = await launchTelegramUri(
      Uri.parse('tg://resolve?domain=minsaav_bot&start=panel'),
      Uri.parse('https://t.me/minsaav_bot?start=panel'),
      override: (uri) async {
        tried.add(uri);
        return uri.scheme == 'tg';
      },
    );
    expect(ok, isTrue);
    expect(tried, hasLength(1));
    tried.clear();
    final fallback = await launchTelegramUri(
      Uri.parse('tg://resolve?domain=minsaav_bot&start=panel'),
      Uri.parse('https://t.me/minsaav_bot?start=panel'),
      override: (uri) async {
        tried.add(uri);
        return uri.scheme == 'https';
      },
    );
    expect(fallback, isTrue);
    expect(tried.map((u) => u.scheme), ['tg', 'https']);
    expect(tgAuthAutoBindDeepLinkUri('dev1', 'abcd').scheme, 'tg');
    expect(tgGroupInviteDeepLinkUri()?.scheme, 'tg');
  });

  test('全手动首启无凭证：立即未绑定出鉴权页，不自动查通解锁', () async {
    final device = await auth.deviceId();
    final gate = Completer<void>();
    auth.debugPostOverride = (path, body) async {
      await gate.future;
      return signer.unlockResponse(device);
    };
    await auth.ensureStartupState().timeout(const Duration(seconds: 2));
    expect(auth.state.value, TgAuthState.unbound);
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(auth.state.value, TgAuthState.unbound);
  });

  test('手动签到：点按钮签成功撤页，状态明示', () async {
    final device = await auth.deviceId();
    var signed = false;
    var appCheckinCalls = 0;
    auth.debugPostOverride = (path, body) async {
      if (path == '/api/app-checkin') {
        appCheckinCalls++;
        expect(body['device_id'], device);
        expect(body['credential'], isNotEmpty);
        signed = true;
        return {
          'ok': true,
          'checkin': {
            'already': false,
            'streak': 3,
            'gained': 16,
            'points': 40,
          },
        };
      }
      return {
        ...signer.unlockResponse(device),
        'checkin': {'signed_today': signed, 'streak': signed ? 3 : 0},
      };
    };
    await auth.checkNow();
    expect(auth.state.value, TgAuthState.unlocked);
    // 自动签到完成撤门放行，不用去群/面板手动签。
    await auth.autoCheckin();
    expect(appCheckinCalls, 1);
    expect(auth.checkinGate.value, isFalse);
    expect(auth.builtinLocked, isFalse);
    expect(auth.checkinStatusText.value, contains('今日已签到'));
    expect(auth.checkinStatusText.value, contains('连签 3 天'));
    expect(await auth.guardRuntime('play'), isTrue);
    // 已签到当天不再重复自动签。
    await auth.checkNow();
    expect(appCheckinCalls, 1);
  });

  test('手动签到失败：只试一次明示原因，不自动重试', () async {
    final device = await auth.deviceId();
    auth.debugAutoCheckinRetryDelay = const Duration(milliseconds: 1);
    auth.debugAutoCheckinCooldown = const Duration(milliseconds: 50);
    var appCheckinCalls = 0;
    auth.debugPostOverride = (path, body) async {
      if (path == '/api/app-checkin') {
        appCheckinCalls++;
        return {'ok': false, 'reason': 'lookup_failed'};
      }
      return {
        ...signer.unlockResponse(device),
        'checkin': {'signed_today': false},
      };
    };
    await auth.checkNow();
    expect(await auth.autoCheckin(), isFalse);
    expect(appCheckinCalls, 1); // 手动只试一次。
    expect(auth.checkinGate.value, isFalse); // 免签到：失败不盖页不锁人。
    expect(auth.checkinStatusText.value, contains('手动签到失败'));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(appCheckinCalls, 1); // 不自动重试。
  });

  test('签到门不锁死：字段缺失/连不上不盖页，本机已签过不重复盖', () async {
    final device = await auth.deviceId();
    // 旧服务端回执无 checkin 字段：不盖页。
    auth.debugPostOverride = (path, body) async =>
        signer.unlockResponse(device);
    await auth.checkNow();
    expect(auth.checkinGate.value, isFalse);
    // 本机今天已确认签过，服务端抖动回未签到也不重复盖。
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'tg_auth_checkin_signed_day_v1',
      TgGroupAuth.checkinToday(),
    );
    auth.debugPostOverride = (path, body) async => {
      ...signer.unlockResponse(device),
      'checkin': {'signed_today': false},
    };
    await auth.checkNow();
    expect(auth.checkinGate.value, isFalse);
  });

  test('免签到启动：今日未签不盖页，已绑定直接进界面', () async {
    final device = await auth.deviceId();
    SharedPreferences.setMockInitialValues({
      'tg_auth_device_id_v1': device,
      'tg_auth_credential_v1': signer.credential(deviceId: device),
      'tg_auth_source_key_v1': base64Encode(signer.sourceKey),
      'tg_auth_tg_id_v1': '42',
    });
    auth.debugPostOverride = (path, body) async => null; // 断网
    await auth.ensureStartupState();
    expect(auth.state.value, TgAuthState.unlocked);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(auth.checkinGate.value, isFalse);
    expect(auth.checkinStatusText.value, contains('免签到'));
  });

  testWidgets('签到页：不自动签，点立即手动签到才签通撤页', (tester) async {
    final device = await auth.deviceId();
    auth.debugPostOverride = (path, body) async {
      if (path == '/api/app-checkin') {
        return {
          'ok': true,
          'checkin': {
            'already': false,
            'streak': 1,
            'gained': 12,
            'points': 12,
          },
        };
      }
      return {
        ...signer.unlockResponse(device),
        'checkin': {'signed_today': true},
      };
    };
    SharedPreferences.setMockInitialValues({
      'tg_auth_device_id_v1': device,
      'tg_auth_credential_v1': signer.credential(deviceId: device),
    });
    auth.state.value = TgAuthState.unlocked;
    auth.checkinGate.value = true;
    auth.checkinStatusText.value = '今日未签到，点「立即手动签到」签到';
    await tester.pumpWidget(const MaterialApp(home: TgCheckinGatePage()));
    expect(find.text('📅 今日手动签到'), findsOneWidget);
    expect(find.text('立即手动签到'), findsOneWidget);
    expect(find.text('打开面板手动签到'), findsOneWidget);
    await tester.pump();
    expect(auth.checkinGate.value, isTrue); // 打开不自动签。
    await tester.tap(find.text('立即手动签到'));
    await tester.pump();
    await tester.pump();
    expect(auth.checkinGate.value, isFalse);
    expect(auth.checkinStatusText.value, contains('今日已签到'));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('放行路线状态：服务端绑定显 server 路线与凭证有效期', () async {
    final device = await auth.deviceId();
    auth.debugPostOverride = (path, body) async => {
      ...signer.unlockResponse(device),
      'checkin': {'signed_today': true},
    };
    await auth.checkNow();
    expect(auth.state.value, TgAuthState.unlocked);
    expect(auth.unlockRoute, 'server');
    expect(auth.credentialExp, isNotNull);
    expect(auth.tgId, '42');
  });

  test('内置源加密包 AES-GCM 往返，错钥解不开', () {
    final rnd = Random(1);
    final key = Uint8List.fromList(List.generate(32, (_) => rnd.nextInt(256)));
    final nonce = Uint8List.fromList(
      List.generate(12, (_) => rnd.nextInt(256)),
    );
    final plain = Uint8List.fromList(utf8.encode('{"sites":[]}'));
    final cipher = pc.GCMBlockCipher(pc.AESEngine())
      ..init(
        true,
        pc.AEADParameters(pc.KeyParameter(key), 128, nonce, Uint8List(0)),
      );
    final blob = Uint8List.fromList([...nonce, ...cipher.process(plain)]);
    expect(TgGroupAuth.decryptBuiltinBlob(blob, key), plain);
    final wrong = Uint8List.fromList(
      List.generate(32, (_) => rnd.nextInt(256)),
    );
    expect(TgGroupAuth.decryptBuiltinBlob(blob, wrong), isNull);
  });
  test('个人包免输入：包内标识 claim 自动解锁，已绑他机明示不重试', () async {
    auth.debugPackageAuthOverride = () async => {
      'v': 1,
      'token': 'pkg-token',
      'tg': 42,
    };
    final paths = <String>[];
    auth.debugPostOverride = (path, body) async {
      paths.add(path);
      expect(body['package_token'], 'pkg-token');
      return signer.unlockResponse(body['device_id'] as String);
    };
    expect(await auth.tryClaimPackageAuth(), isTrue);
    expect(auth.state.value, TgAuthState.unlocked);
    expect(paths, ['/bind/claim-package']);
    expect(auth.packageAuthHint.value, isNull);

    // 已绑他机：定性失效明示换设备，本进程不再重试。
    auth.resetForTest();
    auth.debugEnforcedOverride = true;
    auth.debugPublicKeyJwkOverride = signer.publicJwk;
    auth.debugPackageAuthOverride = () async => {
      'v': 1,
      'token': 'pkg-token',
      'tg': 42,
    };
    var calls = 0;
    auth.debugPostOverride = (path, body) async {
      calls++;
      return {'in_group': false, 'reason': 'already_bound'};
    };
    expect(await auth.tryClaimPackageAuth(), isFalse);
    expect(auth.packageAuthHint.value, contains('已绑定其他设备'));
    expect(await auth.tryClaimPackageAuth(), isFalse);
    expect(calls, 1);
  });
}

void updatePromptTests() {
  test('新版提示：tag 比本机新才提示，解析不出不提示', () {
    expect(TgGroupAuth.authTagNewerThan('2026.12.121', 'v2026.12.122'), isTrue);
    expect(
      TgGroupAuth.authTagNewerThan('2026.12.121', 'v2026.12.121'),
      isFalse,
    );
    expect(
      TgGroupAuth.authTagNewerThan('2026.12.121', 'v2026.12.120'),
      isFalse,
    );
    expect(TgGroupAuth.authTagNewerThan('2026.12.121', null), isFalse);
    expect(TgGroupAuth.authTagNewerThan('0.0.0', 'v2026.12.122'), isTrue);
  });
}

void hashAuthTests() {
  test('regIdHash 与公开仓清单口径一致', () {
    // sha256('hongmeng-reg-id-v1:TESTID1234') 预计算值对账。
    expect(
      TgGroupAuth.regIdHash('TESTID1234'),
      '9a9197eb7ec0ad79895099d6851cba49a97fa3060a2104a690a8dd91685dfed9',
    );
  });
}

void activationTests() {
  test('绑定设备ID提取：稳定哈希派生 device_id，重装同机不变', () {
    final hash = 'a' * 64;
    expect(TgGroupAuth.stableDeviceIdFromKeyHash(hash), 'hm${'a' * 30}');
    expect(TgGroupAuth.stableDeviceIdFromKeyHash(hash).length, 32);
  });
}
