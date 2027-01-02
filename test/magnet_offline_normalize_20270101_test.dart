import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/cloud_drive/cloud_115_offline.dart';
import 'package:fqapp/cloud_drive/magnet_offline.dart';
import 'package:fqapp/cloud_drive/mp_auto_offline.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const sample =
      'magnet:?xt=urn:btih:D21224BE7DC5D954C9D1AFD7584EAA739BB22346'
      '&dn=[javlist.me]';

  test('样本磁力哈希合法dn只有站名不判串号', () {
    expect(magnetHashIsValid('D21224BE7DC5D954C9D1AFD7584EAA739BB22346'),
        isTrue);
    expect(magnetDisplayNameOf(sample), '[javlist.me]');
    expect(magnetDnCodeMismatch(sample, 'SONE-351'), isFalse);
  });

  test('dn方括号编码后提交其余参数保留原样', () {
    // 2027-01-02 用户截图：dn=[javlist.me] 裸方括号粘到
    // 网盘云下载解析失败 0B。= 是参数赋值正常，方括号未
    // 编码不合 URI 规范；编码成 %5B/%5D，哈希大小写与
    // tr 参数逐字保留，已编码的幂等不变。
    const web =
        'magnet:?xt=urn:btih:d21224be7dc5d954c9d1afd7584eaa739bb22346'
        '&dn=[javlist.me]&tr=udp%3A%2F%2Ftracker.example%3A1337';
    const encoded =
        'magnet:?xt=urn:btih:d21224be7dc5d954c9d1afd7584eaa739bb22346'
        '&dn=%5Bjavlist.me%5D&tr=udp%3A%2F%2Ftracker.example%3A1337';
    expect(normalizeMagnetForOffline(web), encoded);
    expect(normalizeMagnetForOffline(encoded), encoded);
    expect(sanitizeMagnetLink(sample),
        'magnet:?xt=urn:btih:D21224BE7DC5D954C9D1AFD7584EAA739BB22346'
        '&dn=%5Bjavlist.me%5D');
    expect(magnetDisplayNameOf(encoded), '[javlist.me]');
  });

  test('批量提取磁力dn方括号不截断', () {
    expect(extractOfflineLinks('链接 $sample 好'), [sample]);
  });

  test('坏哈希规范化回null串号dn判对不上', () {
    expect(normalizeMagnetForOffline('magnet:?xt=urn:btih:XYZ'), isNull);
    expect(
      magnetDnCodeMismatch(
          'magnet:?xt=urn:btih:${'A' * 40}&dn=MIDA-928', 'SONE-351'),
      isTrue,
    );
    expect(
      magnetDnCodeMismatch(
          'magnet:?xt=urn:btih:${'A' * 40}&dn=SONE-351', 'SONE-351'),
      isFalse,
    );
  });

  test('115提交坏磁力不发请求直接明示', () async {
    var sent = 0;
    final client = Pan115OfflineClient(
      client: http.Client(),
      cookie: 'x',
      send: (method, url, {form, userAgent}) async {
        sent++;
        return const [];
      },
    );
    final r = await client.submitOffline('magnet:?xt=urn:btih:XYZ');
    expect(r.ok, isFalse);
    expect(r.message, contains('infohash'));
    expect(sent, 0);
  });

  test('引擎串号磁力不提交自动换下一条', () async {
    SharedPreferences.setMockInitialValues({});
    final submitted = <String>[];
    List<MpAutoTask> saved = [];
    final engine = MpAutoOfflineEngine(
      loadState: () async => (
        subs: <MpSubscription>[],
        tasks: [
          MpAutoTask(
            id: 't1', code: 'SONE-351', title: '作品甲',
            link: 'magnet:?xt=urn:btih:${'B' * 40}&dn=MIDA-928',
            candidateLinks: [
              'magnet:?xt=urn:btih:${'B' * 40}&dn=MIDA-928',
              sample,
            ],
          ),
        ],
        submittedTotal: 0,
      ),
      saveState: (s, t, total) async => saved = t,
      loggedProviders: () async => ['pan115'],
      candidatesFor: (_) async => const [],
      submit: (p, link, title) async {
        submitted.add('$link|$title');
        return true;
      },
      pollDone: (_) async => 'running',
      cleanAds: (_) async => 0,
      ingest: (_) async {},
    );
    final r = await engine.runOnce();
    expect(r.submitted, 1);
    expect(submitted.single, contains('D21224BE'));
    expect(submitted.single, contains('SONE-351'));
    expect(saved.single.status, MpTaskStatus.offlining);
  });

  test('离线等待超72小时判失败换链', () async {
    SharedPreferences.setMockInitialValues({});
    final old = DateTime.now()
        .subtract(const Duration(hours: 80))
        .millisecondsSinceEpoch;
    List<MpAutoTask> saved = [];
    final engine = MpAutoOfflineEngine(
      loadState: () async => (
        subs: <MpSubscription>[],
        tasks: [
          MpAutoTask(
            id: 't2', code: 'SONE-351', title: '作品甲',
            status: MpTaskStatus.offlining, provider: 'pan115',
            link: sample, candidateLinks: [sample],
            updatedMs: old,
          ),
        ],
        submittedTotal: 0,
      ),
      saveState: (s, t, total) async => saved = t,
      loggedProviders: () async => ['pan115'],
      candidatesFor: (_) async => const [],
      submit: (_, _, _) async => true,
      pollDone: (_) async => 'running',
      cleanAds: (_) async => 0,
      ingest: (_) async {},
    );
    await engine.runOnce();
    // 池里只有这条且有磁力来源：回等待等新磁力，文案明示超时。
    expect(saved.single.status, MpTaskStatus.waiting);
    expect(saved.single.message, contains('72小时'));
  });
}
