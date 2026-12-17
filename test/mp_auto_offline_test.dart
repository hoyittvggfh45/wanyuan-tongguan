import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/cloud_drive/cloud_drive_types.dart';
import 'package:fqapp/cloud_drive/cloud_providers.dart'
    show CloudDriveException;
import 'package:fqapp/cloud_drive/mp_auto_offline.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  MpAutoOfflineEngine engine({
    List<MpSubscription> subs = const [],
    List<MpAutoTask> tasks = const [],
    int total = 0,
    List<String> providers = const ['pan115'],
    List<MpCandidate> cands = const [],
    bool submitOk = true,
    String poll = 'done',
    Future<List<MpCandidate>> Function(MpSubscription)? candidatesFn,
    Future<bool> Function(String, String, String)? submitFn,
    Set<String> deleted = const {},
    void Function(List<MpAutoTask>)? onSave,
    void Function(MpAutoTask)? onIngest,
    Future<void> Function(MpAutoTask)? ingestFn,
    int? quotaCap,
  }) {
    return MpAutoOfflineEngine(
      loadState: () async =>
          (subs: subs, tasks: tasks, submittedTotal: total),
      saveState: (s, t, total2) async => onSave?.call(t),
      loggedProviders: () async => providers,
      candidatesFor: candidatesFn ?? (_) async => cands,
      submit: submitFn ?? (_, _, _) async => submitOk,
      pollDone: (_) async => poll,
      cleanAds: (_) async => 2,
      ingest: ingestFn ?? (t) async => onIngest?.call(t),
      deletedKeys: () => deleted,
      quotaCap: quotaCap ?? 1500,
    );
  }

  const sub = MpSubscription(
    kind: MpSubKind.actress, key: 'actress:1', name: '女优甲', personId: 1,
  );
  const cand = (
    code: 'SONE-351', title: '作品甲', actress: '女优甲', cover: '',
    links: ['magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'],
  );

  test('订阅查新自动提交离线', () async {
    List<MpAutoTask> saved = [];
    final r = await engine(
      subs: [sub], cands: [cand], onSave: (t) => saved = t,
    ).runOnce();
    expect(r.newTasks, 1);
    expect(r.submitted, 1);
    expect(saved.single.status, MpTaskStatus.offlining);
    expect(saved.single.provider, 'pan115');
  });

  const codeSub = MpSubscription(
    kind: MpSubKind.code, key: 'code:SONE351', name: '作品甲',
    code: 'SONE-351', movieId: 'db1', cover: 'c.jpg',
  );

  test('番号订阅磁力还没出先建等待任务出现自动补链离线', () async {
    List<MpAutoTask> saved = [];
    var r = await engine(
      subs: [codeSub],
      cands: const [(code: 'SONE-351', title: '作品甲', actress: '',
          cover: 'c.jpg', links: <String>[])],
      onSave: (t) => saved = t,
    ).runOnce();
    expect(r.newTasks, 1);
    expect(r.submitted, 0);
    expect(saved.single.status, MpTaskStatus.waiting);
    expect(saved.single.link, isEmpty);
    expect(saved.single.message, contains('等磁力'));
    expect(r.message, contains('等磁力 1'));
    // 下一轮磁力站出磁力：等待任务补链并提交，不重复建任务。
    r = await engine(
      subs: [codeSub], tasks: saved, cands: [cand],
      onSave: (t) => saved = t,
    ).runOnce();
    expect(r.newTasks, 0);
    expect(r.submitted, 1);
    expect(saved.single.status, MpTaskStatus.offlining);
    expect(saved.single.link, contains('magnet:'));
  });

  test('没登录网盘也先获取磁力建等待任务', () async {
    List<MpAutoTask> saved = [];
    final r = await engine(
      providers: const [], subs: [codeSub], cands: [cand],
      onSave: (t) => saved = t,
    ).runOnce();
    expect(r.newTasks, 1);
    expect(r.submitted, 0);
    expect(saved.single.status, MpTaskStatus.waiting);
    expect(saved.single.link, contains('magnet:'));
    expect(saved.single.message, contains('未登录网盘'));
  });

  test('订阅账本存磁力站作品id封面往返', () {
    final back = MpSubscription.fromJson(codeSub.toJson());
    expect(back.movieId, 'db1');
    expect(back.cover, 'c.jpg');
  });

  test('按番号去重已离线跳过', () async {
    final r = await engine(
      subs: [sub], cands: [cand],
      tasks: const [
        MpAutoTask(id: 'x', code: 'SONE-351', title: '旧',
            status: MpTaskStatus.ingested),
      ],
    ).runOnce();
    expect(r.newTasks, 0);
  });

  test('没登录网盘不跑明示', () async {
    List<MpAutoTask> saved = [];
    final r = await engine(
      providers: const [],
      tasks: const [MpAutoTask(id: 'x', code: 'A-1', title: 't', link: 'magnet:?xt=urn:btih:BBBB')],
      onSave: (t) => saved = t,
    ).runOnce();
    expect(r.submitted, 0);
    expect(r.message, contains('未登录网盘'));
    expect(saved.single.status, MpTaskStatus.waiting);
  });

  test('D25 额度在途口径：终身累计满1500不再暂停提交', () async {
    // 旧口径 total>=1500 终身停摆；现行在途口径只看离线中
    // 任务数，累计再高也照常交（在途满的暂停见 D25 在途测）。
    final r = await engine(
      total: 1500, cands: [cand], subs: [sub],
    ).runOnce();
    expect(r.submitted, 1);
  });

  test('离线完成清广告刮削入库通知', () async {
    MpAutoTask? ingested;
    List<MpAutoTask> saved = [];
    final r = await engine(
      tasks: const [
        MpAutoTask(id: 'x', code: 'SONE-351', title: 't',
            status: MpTaskStatus.offlining, provider: 'pan115'),
      ],
      onSave: (t) => saved = t,
      onIngest: (t) => ingested = t,
    ).runOnce();
    expect(r.ingested, 1);
    expect(saved.single.status, MpTaskStatus.ingested);
    expect(saved.single.adCleaned, 2);
    expect(ingested?.code, 'SONE-351');
  });

  test('离线失败试完磁力等新磁力不落失败', () async {
    // 多磁力切换直到入库：订阅任务没有重试上限终局，
    // 池里全试完留等待等新磁力出现自动再试。
    List<MpAutoTask> saved = [];
    await engine(
      poll: 'failed',
      tasks: const [
        MpAutoTask(id: 'x', code: 'A-1', title: 't', retries: 3,
            link: 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
            status: MpTaskStatus.offlining),
      ],
      onSave: (t) => saved = t,
    ).runOnce();
    expect(saved.single.status, MpTaskStatus.waiting);
    expect(saved.single.link, isEmpty);
    expect(saved.single.message, contains('等新磁力'));
    expect(saved.single.triedLinks.length, 1);
  });

  test('云端单链任务试完落失败', () async {
    List<MpAutoTask> saved = [];
    await engine(
      poll: 'failed:磁力无资源',
      tasks: const [
        MpAutoTask(id: 'x', code: 'A-1', title: 't', source: 'bot',
            link: 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
            status: MpTaskStatus.offlining),
      ],
      onSave: (t) => saved = t,
    ).runOnce();
    expect(saved.single.status, MpTaskStatus.failed);
    expect(saved.single.message, contains('磁力无资源'));
  });

  test('已有磁力等待任务先提交不被慢查新堵住且增量落盘', () async {
    var saves = 0;
    List<MpAutoTask> saved = [];
    final r = await engine(
      subs: [codeSub],
      tasks: const [
        MpAutoTask(id: 'w', code: 'HEZ-945', title: '等待作',
            link: 'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB'),
      ],
      // 查新极慢（模拟多源等满超时）：旧链提交排查新后，
      // 一轮跑不完提交永远 0（129 实报等待7提交0）。
      candidatesFn: (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return [cand];
      },
      onSave: (t) { saves++; saved = t; },
    ).runOnce();
    expect(r.submitted, 2);
    expect(saved.every((t) => t.status != MpTaskStatus.waiting), isTrue);
    // 增量落盘：不是只在轮末存一次。
    expect(saves, greaterThan(2));
  });

  test('115提交失败自动换PikPak', () async {
    List<MpAutoTask> saved = [];
    final tried = <String>[];
    final r = await engine(
      providers: const ['pan115', 'pikpak'],
      tasks: const [
        MpAutoTask(id: 'w', code: 'HEZ-945', title: '等待作',
            link: 'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB'),
      ],
      submitFn: (provider, _, _) async {
        tried.add(provider);
        return provider == 'pikpak';
      },
      onSave: (t) => saved = t,
    ).runOnce();
    expect(tried, ['pan115', 'pikpak']);
    expect(r.submitted, 1);
    expect(saved.single.provider, 'pikpak');
    // 提交后同轮轮询（假件 poll=done）即入库，不再等待。
    expect(saved.single.status, MpTaskStatus.ingested);
  });

  test('多订阅并行查新不串行等满', () async {
    final subs = [
      for (var i = 0; i < 8; i++)
        MpSubscription(kind: MpSubKind.code, key: 'code:A$i',
            name: '作$i', code: 'AAA-00$i'),
    ];
    final sw = Stopwatch()..start();
    final r = await engine(
      subs: subs,
      candidatesFn: (sub) async {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        return [(code: sub.code, title: sub.name, actress: '',
            cover: '', links: [
              'magnet:?xt=urn:btih:${'A' * 39}'
              '${sub.code.codeUnitAt(6)}',
            ])];
      },
    ).runOnce();
    sw.stop();
    expect(r.submitted, 8);
    // 串行要 1.6 秒，4 路并行约 0.4 秒。
    expect(sw.elapsedMilliseconds, lessThan(1200));
  });

  test('广告垃圾判定只清广告不动正片', () {
    CloudDriveFile f(String name, int size, [int? dur]) => CloudDriveFile(
          id: name, name: name, isFolder: false,
          kind: CloudFileKind.video, sizeBytes: size, durationSeconds: dur,
        );
    expect(mpIsAdGarbage(f('xuu62.com.mp4', 900 * 1024 * 1024)), isTrue);
    expect(mpIsAdGarbage(f('广告.txt', 100)), isTrue);
    expect(mpIsAdGarbage(f('game.apk', 100)), isTrue);
    expect(mpIsAdGarbage(f('page.html', 100)), isTrue);
    expect(mpIsAdGarbage(f('SONE-351.mp4', 50 * 1024 * 1024)), isTrue);
    expect(
        mpIsAdGarbage(f('SONE-351.mp4', 900 * 1024 * 1024, 20)), isTrue);
    expect(
        mpIsAdGarbage(f('SONE-351.mp4', 900 * 1024 * 1024, 3600)), isFalse);
    expect(
        mpIsAdGarbage(f('madoubt.com KAM-279.mp4', 900 * 1024 * 1024, 3600)),
        isFalse);
  });

  test('迅雷链接解码', () {
    // thunder:// + base64(AA + url + ZZ)
    expect(
      mpDecodeThunder('thunder://QUFodHRwczovL2V4YW1wbGUuY29tL2EubXA0Wlo='),
      'https://example.com/a.mp4',
    );
  });
  test('已有任务备好磁力的番号订阅不再空查磁力站', () async {
    // 订阅 189 等待 29 的堵点：每轮把全部订阅查一遍。
    // 只有等磁力的那个该查，其余（等待有链/离线中/已入
    // 库）直接跳过。
    final checked = <String>[];
    List<MpAutoTask> saved = [];
    MpSubscription codeSubOf(String code) => MpSubscription(
        kind: MpSubKind.code, key: 'code:${code.replaceAll('-', '')}',
        name: code, code: code);
    final r = await engine(
      subs: [
        codeSubOf('AAA-001'), codeSubOf('BBB-002'),
        codeSubOf('CCC-003'), codeSubOf('DDD-004'),
      ],
      tasks: const [
        MpAutoTask(id: 'a', code: 'AAA-001', title: 'a',
            link: 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'),
        MpAutoTask(id: 'b', code: 'BBB-002', title: 'b',
            status: MpTaskStatus.offlining,
            link: 'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB'),
        MpAutoTask(id: 'c', code: 'CCC-003', title: 'c',
            status: MpTaskStatus.ingested),
        MpAutoTask(id: 'd', code: 'DDD-004', title: 'd'),
      ],
      candidatesFn: (sub) async {
        checked.add(sub.code);
        return [(code: sub.code, title: sub.code, actress: '', cover: '',
            links: ['magnet:?xt=urn:btih:DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD'])];
      },
      onSave: (t) => saved = t,
    ).runOnce();
    expect(checked, ['DDD-004']);
    // AAA 存量等待 + DDD 补链，本轮都提交。
    expect(r.submitted, 2);
    expect(saved.where((t) => t.status == MpTaskStatus.waiting), isEmpty);
  });

  test('离线失败换一条磁力重试不交死链', () async {
    const oldLink =
        'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    const newLink =
        'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
    final submittedLinks = <String>[];
    List<MpAutoTask> saved = [];
    final r = await engine(
      subs: [codeSub],
      poll: 'failed',
      tasks: const [
        MpAutoTask(id: 'x', code: 'SONE-351', title: 't', link: oldLink,
            status: MpTaskStatus.offlining, provider: 'pan115'),
      ],
      cands: const [(code: 'SONE-351', title: '作品甲', actress: '',
          cover: 'c.jpg', links: [oldLink, newLink])],
      submitFn: (_, link, _) async {
        submittedLinks.add(link);
        return true;
      },
      onSave: (t) => saved = t,
    ).runOnce();
    expect(r.submitted, 1);
    expect(submittedLinks, [newLink]);
    expect(saved.single.status, MpTaskStatus.offlining);
    expect(saved.single.retries, 1);
    expect(saved.single.failedLink, oldLink);
  });

  test('离线失败换池里下一条磁力本轮立即提交', () async {
    const a = 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    const b = 'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
    final submittedLinks = <String>[];
    List<MpAutoTask> saved = [];
    final r = await engine(
      poll: 'failed',
      tasks: const [
        MpAutoTask(id: 'x', code: 'A-1', title: 't', link: a,
            candidateLinks: [a, b],
            status: MpTaskStatus.offlining),
      ],
      submitFn: (_, link, _) async {
        submittedLinks.add(link);
        return true;
      },
      onSave: (t) => saved = t,
    ).runOnce();
    expect(r.submitted, 1);
    expect(submittedLinks, [b]);
    expect(saved.single.status, MpTaskStatus.offlining);
    expect(saved.single.retries, 1);
    expect(saved.single.triedLinks.length, 1);
  });

  test('提交原因不明不烧磁力不烧重试且本轮停撞墙', () async {
    // 2026-12-15 晚截图离线中218/等待60/失败10：接口未
    // 给原因的通用拒绝旧口径一律记已试，一轮烧光候选池。
    var calls = 0;
    List<MpAutoTask> saved = [];
    await engine(
      subs: [codeSub], cands: [cand],
      submitFn: (_, _, _) async {
        calls++;
        return false;
      },
      tasks: const [
        MpAutoTask(id: 'w', code: 'HEZ-945', title: '等待作',
            link: 'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
            candidateLinks: [
              'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
              'magnet:?xt=urn:btih:CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC',
            ]),
      ],
      onSave: (t) => saved = t,
    ).runOnce();
    expect(calls, 1);
    expect(saved.length, 2);
    final w = saved.firstWhere((t) => t.id == 'w');
    expect(w.status, MpTaskStatus.waiting);
    expect(w.link, contains('BBBB'));
    expect(w.triedLinks, isEmpty);
    expect(w.retries, 0);
    expect(w.unknownRejects, 1);
    expect(w.message, contains('保留磁力'));
  });

  test('提交原因不明累计满3次才换磁力', () async {
    const a = 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    const b = 'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
    final submittedLinks = <String>[];
    List<MpAutoTask> saved = [];
    await engine(
      tasks: [
        MpAutoTask(id: 'x', code: 'SONE-351', title: 't', link: a,
            candidateLinks: const [a, b], unknownRejects: 2,
            updatedMs: DateTime.now().millisecondsSinceEpoch -
                const Duration(hours: 2).inMilliseconds),
      ],
      submitFn: (_, link, _) async {
        submittedLinks.add(link);
        return link == b;
      },
      onSave: (t) => saved = t,
    ).runOnce();
    expect(submittedLinks, [a, b]);
    expect(saved.single.status, MpTaskStatus.ingested);
    expect(saved.single.triedLinks.length, 1);
    expect(saved.single.unknownRejects, 0);
  });

  test('提交失败分类瞬时与链接无效', () {
    expect(mpSubmitFailureIsTransient('115：请稍后重试'), isTrue);
    expect(mpSubmitFailureIsTransient('115：网络超时'), isTrue);
    expect(mpSubmitFailureIsTransient('115接口报错（错误码 1001）'), isFalse);
    expect(mpSubmitFailureIsLinkInvalid('115：磁力无效'), isTrue);
    expect(mpSubmitFailureIsLinkInvalid('115：资源不存在'), isTrue);
    expect(mpSubmitFailureIsLinkInvalid('115：保存目录不存在'), isFalse);
    expect(mpSubmitFailureIsLinkInvalid('115接口报错（错误码 1001）'), isFalse);
  });

  test('查新分批合并先交不等全部订阅查完', () async {
    final subs = [
      for (var i = 0; i < 5; i++)
        MpSubscription(kind: MpSubKind.code, key: 'code:A$i',
            name: '作$i', code: 'AAA-00$i'),
    ];
    final gate = Completer<void>();
    final submittedLinks = <String>[];
    final run = engine(
      subs: subs,
      candidatesFn: (sub) async {
        if (sub.code == 'AAA-004') await gate.future;
        final digit = sub.code.substring(6);
        return [(code: sub.code, title: sub.name, actress: '', cover: '',
            links: ['magnet:?xt=urn:btih:${digit * 40}'])];
      },
      submitFn: (_, link, _) async {
        submittedLinks.add(link);
        return true;
      },
    ).runOnce();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    // 第 5 个订阅还卡在查新，前 4 个已补链提交。
    expect(submittedLinks.length, 4);
    gate.complete();
    final r = await run;
    expect(r.submitted, 5);
  });

  test('删掉的离线任务不被查新云端任务复活', () async {
    // 用户删了 SONE-351：女优订阅查到、云端任务拉到、
    // 番号订阅残留，三条路都不许把任务建回来/提交。
    List<MpAutoTask> saved = [];
    var checked = 0;
    final r = await engine(
      subs: [sub, codeSub],
      deleted: {'SONE351', 'cloud_9'},
      candidatesFn: (s) async {
        checked++;
        return [cand];
      },
      onSave: (t) => saved = t,
    ).runOnce(extraTasks: const [
      MpAutoTask(id: 'cloud_9', code: 'XYZ-001', title: '云端作',
          link: 'magnet:?xt=urn:btih:CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC'),
      MpAutoTask(id: 'cloud_10', code: 'SONE-351', title: '作品甲',
          link: 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'),
    ]);
    expect(r.newTasks, 0);
    expect(r.submitted, 0);
    expect(saved, isEmpty);
    // 番号订阅已删不空查磁力站，只查女优订阅且候选被墓碑拦。
    expect(checked, 1);
  });

  test('等待任务短周期重试间隔', () {
    expect(
      mpWaitingRetryDelay(const [
        MpAutoTask(id: 'a', code: 'A-1', title: 't',
            link: 'magnet:?xt=urn:btih:AAAA'),
      ]),
      const Duration(minutes: 5),
    );
    expect(
      mpWaitingRetryDelay(const [
        MpAutoTask(id: 'a', code: 'A-1', title: 't'),
      ]),
      const Duration(minutes: 15),
    );
    expect(
      mpWaitingRetryDelay(const [
        MpAutoTask(id: 'a', code: 'A-1', title: 't',
            link: 'magnet:?xt=urn:btih:AAAA',
            message: '等待再交：离线任务数已达上限，自动再交'),
      ]),
      const Duration(minutes: 15),
    );
    // D25 在途口径：在途满等腾名额，15 分钟后重试（不再
    // 终身累计满就永不排）。
    expect(
      mpWaitingRetryDelay(const [
        MpAutoTask(id: 'a', code: 'A-1', title: 't',
            link: 'magnet:?xt=urn:btih:AAAA',
            message: '离线在途已达上限 1500，暂停提交'),
        MpAutoTask(id: 'b', code: 'B-1', title: 't',
            status: MpTaskStatus.ingested),
      ]),
      const Duration(minutes: 15),
    );
  });


  test('提交撞115名额上限不烧重试不落失败且本轮停撞墙', () async {
    // 截图失败33条定根：离线中68条占满名额，后面连交
    // 3轮全被判死，文案还停在等待提交。
    List<MpAutoTask> saved = [];
    var calls = 0;
    await engine(
      tasks: const [
        MpAutoTask(id: 'a', code: 'AAA-001', title: 'a',
            link: 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
            message: '磁力已获取，等待提交离线'),
        MpAutoTask(id: 'b', code: 'BBB-002', title: 'b',
            link: 'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
            message: '磁力已获取，等待提交离线'),
      ],
      submitFn: (_, _, _) async {
        calls++;
        throw CloudDriveException('离线任务数已达上限');
      },
      onSave: (t) => saved = t,
    ).runOnce();
    expect(calls, 1);
    expect(saved.every((t) => t.status == MpTaskStatus.waiting), isTrue);
    expect(saved.every((t) => t.retries == 0), isTrue);
    expect(saved.first.message, contains('已达上限'));
    expect(saved.first.message, isNot(contains('磁力已获取')));
  });

  test('提交回任务已存在转离线中轮询不算失败', () async {
    List<MpAutoTask> saved = [];
    await engine(
      poll: 'running',
      tasks: const [
        MpAutoTask(id: 'a', code: 'AAA-001', title: 'a',
            link: 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'),
      ],
      submitFn: (_, _, _) async =>
          throw CloudDriveException('该任务已存在'),
      onSave: (t) => saved = t,
    ).runOnce();
    expect(saved.single.status, MpTaskStatus.offlining);
    expect(saved.single.retries, 0);
    expect(saved.single.message, contains('已在115离线任务中'));
  });

  test('提交失败真因上屏原因不明保留磁力不落失败', () async {
    List<MpAutoTask> saved = [];
    await engine(
      submitOk: false,
      tasks: const [
        MpAutoTask(id: 'a', code: 'AAA-001', title: 'a', retries: 3,
            link: 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
            message: '磁力已获取，等待提交离线'),
      ],
      onSave: (t) => saved = t,
    ).runOnce();
    expect(saved.single.status, MpTaskStatus.waiting);
    expect(saved.single.link, contains('AAAA'));
    expect(saved.single.message, contains('接口未给原因'));
    expect(saved.single.message, contains('保留磁力'));
    expect(saved.single.message, isNot(contains('等待提交离线')));
    expect(saved.single.triedLinks, isEmpty);
  });

  test('轮询失败带服务端原因上屏', () async {
    List<MpAutoTask> saved = [];
    await engine(
      poll: 'failed:磁力无资源',
      tasks: const [
        MpAutoTask(id: 'x', code: 'A-1', title: 't', retries: 3,
            status: MpTaskStatus.offlining),
      ],
      onSave: (t) => saved = t,
    ).runOnce();
    expect(saved.single.status, MpTaskStatus.waiting);
    expect(saved.single.message, contains('磁力无资源'));
    expect(saved.single.message, contains('等新磁力'));
  });

  test('手动重试有订阅的失败任务换磁力不原链重交', () async {
    SharedPreferences.setMockInitialValues({});
    final store = MpAutoOfflineStore();
    await store.ensureLoaded();
    store.subs = [codeSub];
    store.tasks = const [
      MpAutoTask(id: 'x', code: 'SONE-351', title: 't', retries: 3,
          status: MpTaskStatus.failed,
          link: 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          candidateLinks: [
            'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
            'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
          ],
          message: '提交失败'),
    ];
    await store.retryTask('x');
    expect(store.tasks.single.status, MpTaskStatus.waiting);
    // 池里有未试过的直接换上，不等查新。
    expect(store.tasks.single.link, contains('BBBB'));
    expect(store.tasks.single.failedLink, contains('AAAA'));
    expect(store.tasks.single.message, contains('换一条磁力'));
  });

  test('提交被拒逐条换磁力直到交成入库', () async {
    const a = 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    const b = 'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
    const c = 'magnet:?xt=urn:btih:CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC';
    final submittedLinks = <String>[];
    List<MpAutoTask> saved = [];
    final r = await engine(
      tasks: const [
        MpAutoTask(id: 'x', code: 'SONE-351', title: 't', link: a,
            candidateLinks: [a, b, c]),
      ],
      submitFn: (_, link, _) async {
        submittedLinks.add(link);
        if (link == c) return true;
        throw CloudDriveException('磁力无效');
      },
      onSave: (t) => saved = t,
    ).runOnce();
    // 同一轮里 A、B 被拒逐条换，C 交成并轮询入库。
    expect(submittedLinks, [a, b, c]);
    expect(r.submitted, 1);
    expect(saved.single.status, MpTaskStatus.ingested);
    expect(saved.single.retries, 2);
    expect(saved.single.triedLinks.length, 2);
  });

  test('磁力全试完等新磁力出现自动再试不重交试过的', () async {
    const a = 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    const b = 'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
    List<MpAutoTask> saved = [];
    // 第一轮只有 A 且提交被拒：留等待等新磁力，不落失败。
    await engine(
      subs: [codeSub],
      cands: const [(code: 'SONE-351', title: '作品甲', actress: '',
          cover: 'c.jpg', links: [a])],
      submitFn: (_, _, _) async =>
          throw CloudDriveException('磁力无效'),
      onSave: (t) => saved = t,
    ).runOnce();
    expect(saved.single.status, MpTaskStatus.waiting);
    expect(saved.single.link, isEmpty);
    expect(saved.single.message, contains('等新磁力'));
    // 第二轮磁力站出新磁力 B（A 还在列表里）：只交 B。
    final submittedLinks = <String>[];
    final r = await engine(
      subs: [codeSub], tasks: saved,
      cands: const [(code: 'SONE-351', title: '作品甲', actress: '',
          cover: 'c.jpg', links: [a, b])],
      submitFn: (_, link, _) async {
        submittedLinks.add(link);
        return true;
      },
      onSave: (t) => saved = t,
    ).runOnce();
    expect(submittedLinks, [b]);
    expect(r.submitted, 1);
    expect(saved.single.candidateLinks.length, 2);
  });

  test('旧版失败任务查到新磁力自动复活换磁力', () async {
    const a = 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    const b = 'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
    final submittedLinks = <String>[];
    List<MpAutoTask> saved = [];
    await engine(
      subs: [codeSub],
      tasks: const [
        MpAutoTask(id: 'x', code: 'SONE-351', title: 't', link: a,
            failedLink: a, retries: 3, status: MpTaskStatus.failed,
            message: '提交失败'),
      ],
      cands: const [(code: 'SONE-351', title: '作品甲', actress: '',
          cover: 'c.jpg', links: [a, b])],
      submitFn: (_, link, _) async {
        submittedLinks.add(link);
        return true;
      },
      onSave: (t) => saved = t,
    ).runOnce();
    expect(submittedLinks, [b]);
    expect(saved.single.status, isNot(MpTaskStatus.failed));
  });

  test('候选池与已试记录账本往返', () {
    const t = MpAutoTask(
      id: 'x', code: 'SONE-351', title: 't',
      candidateLinks: [
        'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'magnet:?xt=urn:btih:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
      ],
      triedLinks: ['bt:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'],
    );
    final back = MpAutoTask.fromJson(t.toJson());
    expect(back.candidateLinks.length, 2);
    expect(back.triedLinks.length, 1);
    expect(back.untriedCount, 1);
    expect(back.nextUntriedLink(), contains('BBBB'));
  });

  test('D25 额度在途口径：终身累计超1500不挡新提交', () async {
    List<MpAutoTask> saved = [];
    final r = await engine(
      total: 99999,
      tasks: const [
        MpAutoTask(id: 'a', code: 'AAA-001', title: 'a',
            link: 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
            message: '磁力已获取，等待提交离线'),
      ],
      onSave: (t) => saved = t,
    ).runOnce();
    expect(r.submitted, 1);
    // 本轮随后轮询 done 入库，不停在 waiting 即可。
    expect(saved.single.status, isNot(MpTaskStatus.waiting));
  });

  test('D25 在途达上限才暂停提交', () async {
    List<MpAutoTask> saved = [];
    final r = await engine(
      quotaCap: 1,
      tasks: const [
        MpAutoTask(id: 'x', code: 'XXX-001', title: 'x',
            status: MpTaskStatus.offlining,
            link: 'magnet:?xt=urn:btih:XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX'),
        MpAutoTask(id: 'a', code: 'AAA-001', title: 'a',
            link: 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
            message: '磁力已获取，等待提交离线'),
      ],
      poll: 'running',
      onSave: (t) => saved = t,
    ).runOnce();
    expect(r.submitted, 0);
    expect(saved.last.status, MpTaskStatus.waiting);
    expect(saved.last.message, contains('在途已达上限'));
  });

  test('D27 入库通知失败留标记下轮重试成功清标记', () async {
    List<MpAutoTask> saved = [];
    var ingestCalls = 0;
    // 第一轮：离线完成但 ingest 抛错。
    await engine(
      tasks: const [
        MpAutoTask(id: 'a', code: 'AAA-001', title: 'a',
            status: MpTaskStatus.offlining, provider: 'pan115',
            link: 'magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'),
      ],
      poll: 'done',
      ingestFn: (t) async {
        ingestCalls++;
        throw StateError('通知发送失败');
      },
      onSave: (t) => saved = t,
    ).runOnce();
    expect(saved.single.status, MpTaskStatus.ingested);
    expect(saved.single.ingestPending, isTrue);
    expect(saved.single.ingestAttempts, 1);
    // 第二轮：ingest 成功，清标记。
    await engine(
      tasks: saved,
      ingestFn: (t) async => ingestCalls++,
      onSave: (t) => saved = t,
    ).runOnce();
    expect(ingestCalls, 2);
    expect(saved.single.ingestPending, isFalse);
  });
}
