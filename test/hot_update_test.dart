import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'dart:typed_data';

import 'package:fqapp/security/hardening.dart';
import 'package:fqapp/services/hot_update.dart';
import 'package:fqapp/services/listening_session.dart';

class _FakeGateway implements HotUpdateGateway {
  _FakeGateway({this.update = false, this.fail = false});

  bool available = true;
  bool update;
  bool fail;
  int next = 3;
  int checks = 0;
  int downloads = 0;
  bool downloaded = false;

  @override
  bool get isAvailable => available;
  @override
  Future<int?> currentPatch() async => 2;
  @override
  Future<bool> hasUpdate() async {
    checks++;
    if (fail) throw StateError('offline');
    return update;
  }

  @override
  Future<void> download({
    void Function(int, int)? onProgress,
    void Function(String)? onInstalling,
  }) async {
    downloads++;
    onProgress?.call(100, 100);
    onInstalling?.call('正在安装补丁（解密校验中）…');
    downloaded = true;
  }

  @override
  Future<int?> nextPatch() async => downloaded ? next : 2;
  @override
  String get nextPatchNotes => update ? '修甲、修乙' : '';
  int? signal;
  int signalTarget = 202612148;
  @override
  int? get latestPatch => signal ?? (update ? next : 2);
  @override
  Future<HotPatchSignal?> pollPushSignal() async =>
      signal == null ? null : (targetVersionCode: signalTarget, patch: signal!);
  @override
  Future<({int targetVersionCode, String targetVersion})>
  currentTarget() async => (targetVersionCode: 202612148, targetVersion: '');
  @override
  Future<({int targetVersionCode, String targetVersion})> nextTarget() async =>
      downloaded
      ? (targetVersionCode: 202612148, targetVersion: '')
      : (targetVersionCode: 0, targetVersion: '');
  @override
  int get latestTargetVersionCode => signalTarget;
}

void main() {
  test('不可用网关全链静默，手动检查明说不支持', () async {
    final service = HotUpdateService();
    await service.checkAutomatically();
    expect(service.state.value.phase, HotUpdatePhase.unavailable);
    final state = await service.checkManually();
    expect(state.phase, HotUpdatePhase.unavailable);
    expect(state.message, contains('不支持热更新'));
  });

  test('有补丁下载落盘进待重启，补丁号齐', () async {
    final gateway = _FakeGateway(update: true);
    final service = HotUpdateService(gateway: gateway);
    await service.checkAutomatically();
    expect(service.state.value.phase, HotUpdatePhase.restartRequired);
    expect(service.state.value.currentPatch, 2);
    expect(service.state.value.nextPatch, 3);
    expect(service.state.value.notes, '修甲、修乙');
    expect(gateway.downloads, 1);
  });

  test('无补丁报已是最新不下载', () async {
    final gateway = _FakeGateway();
    final service = HotUpdateService(gateway: gateway);
    final state = await service.checkManually();
    expect(state.phase, HotUpdatePhase.upToDate);
    expect(gateway.downloads, 0);
  });

  test('听书中自动延后不伪装已最新，手动检查真下载', () async {
    // 2026-12-27 用户截图：当前补丁86、仓库最新88、听书
    // 胶囊在播，软件更新页写已是最新不下载不弹窗。定根
    // 手动查走到下载前被听书闸整轮延后。
    ListeningSession.instance.update(
      bookId: 'book',
      chapterId: '1',
      chapterTitle: '第一章',
      position: const Duration(seconds: 10),
      duration: const Duration(minutes: 5),
      playing: true,
    );
    try {
      final gateway = _FakeGateway(update: true)..signal = 3;
      final service = HotUpdateService(gateway: gateway);
      // 自动轮次（程序化调用）听书中延后：不下载、说明照实。
      final auto = await service.checkManually(userInitiated: false);
      expect(gateway.downloads, 0);
      expect(auto.phase, HotUpdatePhase.upToDate);
      expect(auto.message, contains('延后'));
      expect(auto.latestPatch, 3);
      // 用户手动检查不被听书挡：真下载进待重启、欠一次弹窗。
      final manual = await service.checkManually();
      expect(gateway.downloads, 1);
      expect(manual.phase, HotUpdatePhase.restartRequired);
      expect(manual.nextPatch, 3);
      expect(service.manualPromptRequested, isTrue);
      expect(service.needsRestartPrompt, isTrue);
    } finally {
      ListeningSession.instance.clear();
    }
  });

  test('听书暂停久了自动检查放行，刚停仍让路', () async {
    // 2026-12-29 鸿蒙群反馈从补丁92起不自动热更新、93了
    // 还是91：暂停的听书会话 active 恒真，自动查/信号/
    // 弹窗被无限期挡住。真在播或刚停 2 分钟内让路，暂停
    // 超过宽限自动下载照常。
    ListeningSession.instance.update(
      bookId: 'book',
      chapterId: '1',
      chapterTitle: '第一章',
      position: const Duration(seconds: 10),
      duration: const Duration(minutes: 5),
      playing: false,
    );
    try {
      final gateway = _FakeGateway(update: true)..signal = 3;
      var now = DateTime.now();
      final service = HotUpdateService(gateway: gateway, now: () => now);
      await service.checkAutomatically();
      expect(gateway.downloads, 0, reason: '刚暂停仍在宽限内让路');
      now = now.add(const Duration(minutes: 10));
      await service.checkAutomatically();
      expect(gateway.downloads, 1, reason: '暂停久了自动下载放行');
      expect(service.state.value.phase, HotUpdatePhase.restartRequired);
      expect(service.state.value.nextPatch, 3);
    } finally {
      ListeningSession.instance.clear();
    }
  });

  test('待重启就绪跳过不过期挡新补丁，超30分钟重查清单', () async {
    final gateway = _FakeGateway(update: true)..signal = 3;
    var now = DateTime(2026, 12, 29, 1);
    final service = HotUpdateService(gateway: gateway, now: () => now);
    await service.checkAutomatically();
    expect(service.state.value.nextPatch, 3);
    expect(gateway.downloads, 1);
    // 仓库又上补丁4，信号轮询没送到：30 分钟内定时查跳过
    // 不重下，超 30 分钟必须重查清单发现新号并下载。
    gateway
      ..next = 4
      ..signal = 4
      ..downloaded = false;
    now = now.add(const Duration(minutes: 10));
    await service.checkAutomatically();
    expect(gateway.downloads, 1);
    now = now.add(const Duration(minutes: 25));
    await service.checkAutomatically();
    expect(gateway.downloads, 2);
    expect(service.state.value.nextPatch, 4);
  });

  testWidgets('听书中手动欠的重启弹窗真弹，自动不弹', (tester) async {
    ListeningSession.instance.update(
      bookId: 'book',
      chapterId: '1',
      chapterTitle: '第一章',
      position: const Duration(seconds: 10),
      duration: const Duration(minutes: 5),
      playing: true,
    );
    try {
      final gateway = _FakeGateway(update: true);
      final service = HotUpdateService(gateway: gateway);
      await service.checkManually();
      expect(service.state.value.phase, HotUpdatePhase.restartRequired);
      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              ctx = context;
              return const Scaffold(body: Text('软件更新'));
            },
          ),
        ),
      );
      final prompt = service.promptRestartIfNeeded(ctx, force: true);
      await tester.pumpAndSettle();
      expect(find.text('热更新已自动下载'), findsOneWidget);
      await tester.tap(find.text('下次打开时生效'));
      await tester.pumpAndSettle();
      expect(await prompt, isFalse);
      expect(service.manualPromptRequested, isFalse);
    } finally {
      ListeningSession.instance.clear();
    }
  });

  test('检查失败不抛错，下轮可再试', () async {
    final gateway = _FakeGateway(fail: true);
    final service = HotUpdateService(gateway: gateway);
    await service.checkAutomatically();
    expect(service.state.value.phase, HotUpdatePhase.failed);
    gateway.fail = false;
    final state = await service.checkManually();
    expect(state.phase, HotUpdatePhase.upToDate);
  });

  test('自动检查 3 分钟节流，手动不受节流', () async {
    final gateway = _FakeGateway();
    var now = DateTime(2026, 12, 16, 9);
    final service = HotUpdateService(gateway: gateway, now: () => now);
    await service.checkAutomatically();
    await service.checkAutomatically();
    expect(gateway.checks, 1);
    now = now.add(const Duration(minutes: 2));
    await service.checkAutomatically();
    expect(gateway.checks, 1);
    now = now.add(const Duration(minutes: 1));
    await service.checkAutomatically();
    expect(gateway.checks, 2);
    await service.checkManually();
    expect(gateway.checks, 3);
  });

  test('仓库推送信号见新补丁号立即后台下载', () async {
    final gateway = _FakeGateway(update: true)..signal = 3;
    final service = HotUpdateService(gateway: gateway);
    await service.pollPushSignal();
    expect(gateway.checks, 1);
    expect(gateway.downloads, 1);
    expect(service.state.value.phase, HotUpdatePhase.restartRequired);
    expect(service.state.value.latestPatch, 3);
    expect(service.state.value.lastCheckedAt, isNotNull);
  });

  test('切换界面/重启已下载就绪不重复下载', () async {
    final gateway = _FakeGateway(update: true)..signal = 3;
    final service = HotUpdateService(gateway: gateway);
    await service.checkAutomatically();
    expect(gateway.downloads, 1);
    // 切换界面/回前台/手动进更新页：保持待重启，不重下。
    await service.checkAutomatically(force: true);
    await service.checkManually();
    await service.pollPushSignal();
    expect(gateway.downloads, 1);
    expect(service.state.value.phase, HotUpdatePhase.restartRequired);
    // 重启后新服务：原生落盘已有补丁3，清单比对后不重下。
    final restarted = HotUpdateService(gateway: gateway);
    await restarted.checkAutomatically();
    expect(gateway.downloads, 1);
    expect(restarted.state.value.phase, HotUpdatePhase.restartRequired);
    expect(restarted.state.value.nextPatch, 3);
  });

  testWidgets('补丁下载完自动弹窗提示重启：同补丁弹一次，手动检查/新补丁再弹', (tester) async {
    final gateway = _FakeGateway(update: true);
    final service = HotUpdateService(gateway: gateway);
    await service.checkAutomatically();
    expect(service.needsRestartPrompt, isTrue);

    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            ctx = context;
            return const Scaffold(body: Text('首页'));
          },
        ),
      ),
    );

    // 自动弹窗：标题/补丁号/立即重启都在。
    final first = service.promptRestartIfNeeded(ctx);
    await tester.pumpAndSettle();
    expect(find.text('热更新已自动下载'), findsOneWidget);
    expect(find.textContaining('补丁3 已自动下载完成'), findsOneWidget);
    expect(find.text('立即重启'), findsOneWidget);
    await tester.tap(find.text('下次打开时生效'));
    await tester.pumpAndSettle();
    expect(await first, isFalse);
    expect(service.needsRestartPrompt, isFalse);

    // 同一补丁本进程不再弹。
    expect(await service.promptRestartIfNeeded(ctx), isFalse);
    await tester.pumpAndSettle();
    expect(find.text('热更新已自动下载'), findsNothing);

    // 手动检查（进软件更新页/点检查更新）清已弹标记，再弹窗。
    await service.checkManually();
    expect(service.needsRestartPrompt, isTrue);
    final second = service.promptRestartIfNeeded(ctx);
    await tester.pumpAndSettle();
    expect(find.text('热更新已自动下载'), findsOneWidget);
    await tester.tap(find.text('下次打开时生效'));
    await tester.pumpAndSettle();
    expect(await second, isFalse);

    // 新补丁号照常弹，不被旧补丁的已弹标记挡住。
    gateway.next = 4;
    await service.checkAutomatically();
    // 自动检查被 10 分钟节流挡时手动查同样进待重启新补丁。
    if (service.state.value.nextPatch != 4) await service.checkManually();
    expect(service.state.value.nextPatch, 4);
    expect(service.needsRestartPrompt, isTrue);
    final third = service.promptRestartIfNeeded(ctx);
    await tester.pumpAndSettle();
    expect(find.textContaining('补丁4 已自动下载完成'), findsOneWidget);
    await tester.tap(find.text('立即重启'));
    await tester.pumpAndSettle();
    // 测试机非 Android，重启桥回 false，但弹窗已走完立即重启选择。
    expect(await third, isFalse);
    expect(find.text('热更新已自动下载'), findsNothing);
  });

  test('隔离解密入口：容器解出明文与SHA，坏容器回空', () {
    final key = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
    final plain = Uint8List.fromList(List<int>.generate(4096, (i) => i % 251));
    final enc = HmEnc.encrypt(plain, purpose: 'hotpatch-libapp', key: key);
    final ok = decryptHotPatchJob((bytes: enc, key: key));
    expect(ok.plain, plain);
    expect(ok.sha256Hex.length, 64);
    final bad = decryptHotPatchJob((bytes: plain, key: key));
    expect(bad.plain, isNull);
    expect(hotUpdateFailureReason(StateError('补丁解密失败')), '补丁解密失败');
  });

  test('热补丁通道恒鉴权版，测试版转私有走鉴权版热更新', () {
    expect(kHotPatchFlavor, 'auth');
  });

  test('版本展示带补丁号', () {
    expect(HotUpdateService.versionLabel('2026.12.134', null), '2026.12.134');
    expect(HotUpdateService.versionLabel('2026.12.134', 3), '2026.12.134·补丁3');
    // 补丁不改整包版本号（2026-12-21 用户令）：吃到目标
    // 153 的补丁、没装 153 整包，仍显已装基线 152·补丁N。
    expect(
      HotUpdateService.versionLabel(
        '2026.12.152',
        27,
        targetVersion: '2026.12.153',
      ),
      '2026.12.152·补丁27',
    );
  });

  HotPatchEntry entry({
    String flavor = 'auth',
    int base = 202612148,
    int patch = 1,
    String flutter = '3.50.0',
    String sig = '',
    String notes = '',
    int minBase = 0,
    int maxBase = 0,
    String targetVersion = '',
    int targetCode = 0,
    String kind = '',
    List<HotPatchBundleFile> files = const <HotPatchBundleFile>[],
    List<String> urls = const [
      'https://github.com/hoyittvggfh45/fanren-apk-plugins/releases/download/hotpatch-auth-202612148-1/libapp.so',
    ],
  }) => HotPatchEntry(
    flavor: flavor,
    baseVersionCode: base,
    patch: patch,
    flutterVersion: flutter,
    urls: urls,
    sha256: 'a' * 64,
    size: 1024,
    notes: notes,
    sig: sig,
    minBaseVersionCode: minBase,
    maxBaseVersionCode: maxBase,
    targetVersion: targetVersion,
    targetVersionCode: targetCode,
    kind: kind,
    files: files,
  );

  test('清单条目解析：镜像并入下载地址，坏条目丢弃', () {
    final parsed = HotPatchEntry.fromJson(<String, Object?>{
      'flavor': 'auth',
      'baseVersionCode': 202612133,
      'patch': 2,
      'flutter': '3.50.0',
      'url': 'https://github.com/x/libapp.so',
      'mirrors': ['https://gh-proxy.com/https://github.com/x/libapp.so'],
      'sha256': 'A' * 64,
      'size': 2048,
    });
    expect(parsed, isNotNull);
    expect(parsed!.urls.length, 2);
    expect(parsed.sha256, 'a' * 64);
    expect(HotPatchEntry.fromJson(<String, Object?>{'patch': 1}), isNull);
    expect(HotPatchEntry.fromJson('junk'), isNull);
  });

  test('挑补丁：flavor/基线/Flutter 版本全对上才下，取最新号', () {
    final entries = [
      entry(patch: 1),
      entry(patch: 3),
      entry(patch: 9, flavor: 'test'),
      entry(patch: 8, base: 202612147),
      entry(patch: 7, flutter: '3.44.0'),
    ];
    final picked = selectHotPatch(
      entries,
      flavor: 'auth',
      baseVersionCode: 202612148,
      flutterVersion: '3.50.0',
      installedPatch: 0,
      blacklist: const <String>{},
    );
    expect(picked?.patch, 3);
  });

  test('挑补丁：已装更新或黑名单里的不重复下', () {
    final entries = [entry(patch: 2), entry(patch: 3)];
    expect(
      selectHotPatch(
        entries,
        flavor: 'auth',
        baseVersionCode: 202612148,
        flutterVersion: '3.50.0',
        installedPatch: 3,
        blacklist: const <String>{},
      ),
      isNull,
    );
    expect(
      selectHotPatch(
        entries,
        flavor: 'auth',
        baseVersionCode: 202612148,
        flutterVersion: '3.50.0',
        installedPatch: 0,
        blacklist: const {'202612148:3'},
      )?.patch,
      2,
    );
  });

  test('下载候选序：镜像优先直链垫底，单镜像自动补加速前缀', () {
    final e = HotPatchEntry(
      flavor: 'auth',
      baseVersionCode: 202612148,
      patch: 2,
      flutterVersion: '3.50.0',
      urls: const [
        'https://github.com/hoyittvggfh45/fanren-apk-plugins/releases/download/hotpatch-auth-202612148-2/libapp.so',
        'https://gh-proxy.com/https://github.com/hoyittvggfh45/fanren-apk-plugins/releases/download/hotpatch-auth-202612148-2/libapp.so',
      ],
      sha256: 'a' * 64,
      size: 1024,
    );
    final urls = hotPatchDownloadUrls(e);
    expect(urls.first, startsWith('https://gh-proxy.com/'));
    expect(urls, contains(startsWith('https://gh-proxy.playdreamer.cn/')));
    expect(urls, contains(startsWith('https://gh-proxy.org/')));
    expect(urls.last, startsWith('https://github.com/'));
    expect(urls.toSet().length, urls.length);
  });

  test('清单签名：过渡豁免外无签名拒，签名对上放行，篡改拒', () {
    // 148 补丁≤4 无签名过渡放行；补丁5 无签名拒。
    expect(verifyHotPatchEntry(entry(patch: 4)), isTrue);
    expect(verifyHotPatchEntry(entry(patch: 5)), isFalse);
    expect(verifyHotPatchEntry(entry(base: 202612149, patch: 1)), isFalse);
    // 发布机私钥签的夹具条目（sig 公开无害）：验签过。
    final signed = entry(
      patch: 5,
      notes: '弹窗显示更新内容、爬虫工具包上架',
      urls: const [
        'https://github.com/hoyittvggfh45/fanren-apk-plugins/releases/download/hotpatch-auth-202612148-5/libapp.so',
        'https://gh-proxy.com/https://github.com/hoyittvggfh45/fanren-apk-plugins/releases/download/hotpatch-auth-202612148-5/libapp.so',
      ],
      sig:
          'v6X2uQUlF1qAOPlxx0QPQ13qE1fCAq3yz72FMd5RuaaQUahn7Uh4NQgJPhlVXcuT6Za3PIpYRkKfVQBT_eRO0A',
    );
    expect(verifyHotPatchEntry(signed), isTrue);
    // 篡改 sha256 后签名失效（代理改清单下不了毒补丁）。
    final tampered = HotPatchEntry(
      flavor: signed.flavor,
      baseVersionCode: signed.baseVersionCode,
      patch: signed.patch,
      flutterVersion: signed.flutterVersion,
      urls: signed.urls,
      sha256: 'b' * 64,
      size: signed.size,
      sig: signed.sig,
    );
    expect(verifyHotPatchEntry(tampered), isFalse);
    // 篡改更新内容文案同样过不了验签（弹窗文案签名覆盖）。
    final tamperedNotes = HotPatchEntry(
      flavor: signed.flavor,
      baseVersionCode: signed.baseVersionCode,
      patch: signed.patch,
      flutterVersion: signed.flutterVersion,
      urls: signed.urls,
      sha256: signed.sha256,
      size: signed.size,
      notes: '假更新内容',
      sig: signed.sig,
    );
    expect(verifyHotPatchEntry(tamperedNotes), isFalse);
    // 旧原文签名（148 补丁5 过渡，补丁4 旧代码同认）也放行。
    final legacySigned = HotPatchEntry(
      flavor: signed.flavor,
      baseVersionCode: signed.baseVersionCode,
      patch: signed.patch,
      flutterVersion: signed.flutterVersion,
      urls: signed.urls,
      sha256: signed.sha256,
      size: signed.size,
      notes: signed.notes,
      sig:
          'ppukxAWFuqZIBOUhKSlYdkdn6Y4QwyitvFWTkGqI3AfTgq27OTvpLyLszc5_hlMxsVq81Ri0zKSxkg296dUFlA',
    );
    expect(verifyHotPatchEntry(legacySigned), isTrue);
    // 挑补丁同闸：无签名补丁5 不选，签名补丁5 选。
    expect(
      selectHotPatch(
        [entry(patch: 5)],
        flavor: 'auth',
        baseVersionCode: 202612148,
        flutterVersion: '3.50.0',
        installedPatch: 4,
        blacklist: const <String>{},
      ),
      isNull,
    );
    expect(
      selectHotPatch(
        [signed],
        flavor: 'auth',
        baseVersionCode: 202612148,
        flutterVersion: '3.50.0',
        installedPatch: 4,
        blacklist: const <String>{},
      )?.patch,
      5,
    );
  });

  test('补丁 URL 白名单：镜像保留，任意主机拒', () {
    expect(
      hotPatchUrlAllowed(
        'https://gh-proxy.com/https://github.com/hoyittvggfh45/fanren-apk-plugins/releases/download/x/libapp.so',
      ),
      isTrue,
    );
    expect(hotPatchUrlAllowed('https://evil.example/libapp.so'), isFalse);
    expect(
      hotPatchUrlAllowed(
        'http://github.com/hoyittvggfh45/fanren-apk-plugins/x',
      ),
      isFalse,
    );
  });

  test('ELF 闸：arm64 头过，错包/半截挡', () {
    final head = List<int>.filled(20, 0);
    head[0] = 0x7F;
    head[1] = 0x45;
    head[2] = 0x4C;
    head[3] = 0x46;
    head[4] = 2;
    head[5] = 1;
    head[18] = 183;
    expect(isArm64ElfHead(head), isTrue);
    head[18] = 62; // x86_64
    expect(isArm64ElfHead(head), isFalse);
    expect(isArm64ElfHead(head.sublist(0, 10)), isFalse);
  });
  test('重启弹窗正文带更新内容条目，无 notes 不摆空段', () {
    final text = hotPatchPromptText(5, '弹窗显示更新内容、爬虫工具包上架；清单签名');
    expect(text, contains('补丁5 已自动下载完成'));
    expect(text, contains('更新内容：'));
    expect(text, contains('· 弹窗显示更新内容'));
    expect(text, contains('· 爬虫工具包上架'));
    expect(text, contains('· 清单签名'));
    expect(text, contains('立即重启'));
    expect(hotPatchPromptText(5, ''), isNot(contains('更新内容')));
    expect(hotPatchPromptText(null, ''), contains('新补丁'));
  });

  test('全版本：旧基线在范围内吃目标版补丁，排序先比目标版', () {
    final range = entry(
      base: 202612150,
      patch: 1,
      minBase: 202612149,
      targetVersion: '2026.12.150',
      targetCode: 202612150,
      urls: const [
        'https://github.com/hoyittvggfh45/fanren-apk-plugins/releases/download/hotpatch-auth-202612150-1/libapp.so',
      ],
    );
    expect(range.appliesToBase(202612149), isTrue);
    expect(range.appliesToBase(202612150), isTrue);
    expect(range.appliesToBase(202612148), isFalse);
    expect(range.appliesToBase(202612151), isFalse);
    // 149 已装补丁7，目标150补丁1 仍是更新（补丁号重置）。
    final picked = selectHotPatch(
      [range],
      flavor: 'auth',
      baseVersionCode: 202612149,
      flutterVersion: '3.50.0',
      installedPatch: 7,
      installedTargetVersionCode: 202612149,
      blacklist: const <String>{},
      verifyEntry: (_) => true,
    );
    expect(picked?.effectiveTargetVersionCode, 202612150);
    // 已热更到150补丁1后不再重复下；黑名单按目标版:补丁号。
    expect(
      selectHotPatch(
        [range],
        flavor: 'auth',
        baseVersionCode: 202612149,
        flutterVersion: '3.50.0',
        installedPatch: 1,
        installedTargetVersionCode: 202612150,
        blacklist: const <String>{},
        verifyEntry: (_) => true,
      ),
      isNull,
    );
    expect(
      selectHotPatch(
        [range],
        flavor: 'auth',
        baseVersionCode: 202612149,
        flutterVersion: '3.50.0',
        installedPatch: 7,
        installedTargetVersionCode: 202612149,
        blacklist: const {'202612150:1'},
        verifyEntry: (_) => true,
      ),
      isNull,
    );
    // 无签名范围条目一律拒（v3 字段必须签名覆盖）。
    expect(verifyHotPatchEntry(range), isFalse);
  });

  test('补丁包路径白名单与 v3 签名原文', () {
    expect(hotPatchBundlePathAllowed('libapp.so'), isTrue);
    expect(hotPatchBundlePathAllowed('native/libflutter.so'), isTrue);
    expect(hotPatchBundlePathAllowed('assets/config/config.json'), isTrue);
    expect(hotPatchBundlePathAllowed('python/py_spider_host.py'), isTrue);
    expect(hotPatchBundlePathAllowed('dex/entry.dex'), isTrue);
    expect(hotPatchBundlePathAllowed('exec/tool'), isTrue);
    expect(hotPatchBundlePathAllowed('../evil.so'), isFalse);
    expect(hotPatchBundlePathAllowed('/etc/passwd'), isFalse);
    expect(hotPatchBundlePathAllowed('native/sub/libx.so'), isFalse);
    expect(hotPatchBundlePathAllowed('res/drawable/x.png'), isFalse);
    final bundle = entry(
      base: 202612150,
      patch: 1,
      minBase: 202612149,
      targetVersion: '2026.12.150',
      targetCode: 202612150,
      kind: 'bundle',
      notes: '原生与资产热更',
      urls: const [
        'https://github.com/hoyittvggfh45/fanren-apk-plugins/releases/download/hotpatch-auth-202612150-1/bundle.zip',
      ],
      files: [
        HotPatchBundleFile(path: 'libapp.so', sha256: 'b' * 64, size: 1024),
        HotPatchBundleFile(
          path: 'native/libflutter.so',
          sha256: 'c' * 64,
          size: 512,
        ),
      ],
    );
    final canonical = hotPatchEntryCanonicalV3(bundle);
    expect(canonical, startsWith('hotpatch-v3\nauth\n202612150\n1\n'));
    expect(
      canonical,
      contains('202612149\n0\n2026.12.150\n202612150\nbundle\n'),
    );
    expect(canonical, contains('libapp.so:${'b' * 64}:1024'));
    expect(bundle.isBundle, isTrue);
    expect(verifyHotPatchEntry(bundle), isFalse);
  });
}
