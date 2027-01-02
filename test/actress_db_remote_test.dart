import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_db_market.dart';
import 'package:fqapp/actress/actress_db_remote.dart';
import 'package:fqapp/actress/actress_library_db.dart';

/// 双路批单测：远程分片客户端（假拉取）、模式、查询口改道、
/// 远程模式不自动加载。分片假件按生成脚本同行形构造。
void main() {
  Map<String, List<int>> buildRemoteFiles() {
    List<int> shard(Object payload) =>
        gzip.encode(utf8.encode(jsonEncode(payload)));
    Map<String, dynamic> ref(String file, List<int> bytes, int count) => {
      'file': file,
      'sha256': sha256.convert(bytes).toString(),
      'size': bytes.length,
      'count': count,
    };

    final roster = shard([
      ['cate-a', '女优甲', 'https://img/a.jpg', 2],
      ['cate-b', '女优乙', '', 1],
    ]);
    final workRow = [
      'abc-123',
      'ABC-123 标题',
      'https://img/p.jpg',
      '有码',
      '标签一|标签二',
      '',
      '女优甲',
      [
        ['https://cdn.test/abc-123/index.m3u8', 'local'],
        ['magnet:?xt=urn:btih:AAAA', 'magnet'],
      ],
    ];
    final workBucket = ActressDbRemoteClient.bucketOf(
      'abc-123',
      ActressDbRemoteClient.workBuckets,
    );
    final works = shard([workRow]);
    final actressBucket = ActressDbRemoteClient.bucketOf(
      'cate-a',
      ActressDbRemoteClient.actressBuckets,
    );
    final actress = shard({
      'cate-a': [
        ['abc-123', 'ABC-123 标题', 'https://img/p.jpg', '有码'],
      ],
    });
    final manifest = utf8.encode(
      jsonEncode({
        'format': 'actress_remote_shards',
        'version': '20261215slim3test',
        'counts': {'works': 1, 'actresses': 2, 'playUrls': 1},
        'categories': [
          {'name': '有码', 'count': 1},
        ],
        'roster': ref('roster.json.gz', roster, 2),
        'workShards': {
          '$workBucket': ref('works/$workBucket.json.gz', works, 1),
        },
        'actressShards': {
          '$actressBucket': ref('actress/$actressBucket.json.gz', actress, 1),
        },
      }),
    );
    return {
      'manifest.json': manifest,
      'roster.json.gz': roster,
      'works/$workBucket.json.gz': works,
      'actress/$actressBucket.json.gz': actress,
    };
  }

  ActressDbRemoteClient fakeClient(
    Map<String, List<int>> files, {
    List<String>? fetched,
    Future<List<int>?> Function(String relative)? authFetcher,
  }) {
    return ActressDbRemoteClient(
      authFetcher: authFetcher,
      baseCandidates: [Uri.parse('https://example.test/actress-remote/')],
      cacheDirectoryProvider: () async =>
          Directory.systemTemp.createTemp('actress_remote_test'),
      fetcher: (uri) async {
        final relative = uri.path.split('/actress-remote/').last;
        fetched?.add(relative);
        final bytes = files[relative];
        if (bytes == null) throw const FormatException('404');
        return bytes;
      },
    );
  }

  test('分桶算法向量钉死（与生成脚本一致）', () {
    // FNV-1a 空串 = offset basis 0x811c9dc5。
    expect(ActressDbRemoteClient.bucketOf('', 128), 0x811c9dc5 % 128);
    // 与 tools/actress_remote_shards.py bucket_of 同向量。
    expect(ActressDbRemoteClient.bucketOf('abc-123', 128), 102);
    expect(ActressDbRemoteClient.bucketOf('cate-a', 64), 48);
    expect(ActressDbRemoteClient.bucketOf('003t28-262', 128), 11);
  });

  test('远程读：名单搜索/番号精确/女优作品只拉命中分片', () async {
    final fetched = <String>[];
    final client = fakeClient(buildRemoteFiles(), fetched: fetched);

    final manifest = await client.manifest();
    expect(manifest.version, '20261215slim3test');
    expect(manifest.works, 1);

    final actresses = await client.searchActresses('甲');
    expect(actresses.total, 1);
    expect(actresses.items.single['name'], '女优甲');
    expect(actresses.items.single['count'], 2);

    final work = await client.workById('ABC-123');
    expect(work?['title'], 'ABC-123 标题');
    // 与本地库 detail 同形状：playUrls 是地址字符串列表
    // （详情页按字符串收本地线），磁力另拆 magnetUrls。
    expect(work?['playUrls'], [
      'https://cdn.test/abc-123/index.m3u8',
      'magnet:?xt=urn:btih:AAAA',
    ]);
    expect(work?['magnetUrls'], ['magnet:?xt=urn:btih:AAAA']);
    expect(work?['play'], 'https://cdn.test/abc-123/index.m3u8');
    expect(work?['actresses'], ['女优甲']);
    expect(await client.workById('zzz-999'), isNull);

    final works = await client.handleOp({'op': 'works', 'actress': '女优甲'});
    expect(works['ok'], isTrue);
    expect((works['items'] as List).single['vodId'], 'abc-123');

    // 只拉了清单+名单+作品一桶+女优一桶，没整包。
    expect(fetched.length, 4);
  });

  test('远程分片校验不过明说失败', () async {
    final files = buildRemoteFiles();
    files['roster.json.gz'] = gzip.encode(utf8.encode('[]'));
    final client = fakeClient(files);
    await expectLater(
      client.roster(),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('校验'),
        ),
      ),
    );
  });

  test('查询口：远程模式走远程，自动模式没本地库走远程', () async {
    final client = fakeClient(buildRemoteFiles());
    for (final mode in [ActressDbAccessMode.remote, ActressDbAccessMode.auto]) {
      final fallback = ActressLibraryDbFallback(
        pathResolver: () async => null,
        opener: (_) async => null,
        remoteClient: client,
        modeLoader: () async => mode,
      );
      final result = await fallback.handle({'op': 'search', 'q': 'abc-123'});
      expect(result['ok'], isTrue, reason: '$mode');
      expect((result['items'] as List).single['vodId'], 'abc-123');
    }
  });

  test('查询口：加载模式不走远程', () async {
    final fallback = ActressLibraryDbFallback(
      pathResolver: () async => null,
      opener: (_) async => null,
      remoteClient: fakeClient(buildRemoteFiles()),
      modeLoader: () async => ActressDbAccessMode.load,
    );
    final result = await fallback.handle({'op': 'search', 'q': 'abc-123'});
    expect(result['ok'], isFalse);
    expect('${result['error']}', contains('还没激活'));
  });

  test('远程模式不自动加载整包', () async {
    ActressDbOnlineAutoLoad.resetForTest();
    var starterCalled = false;
    final result = await ActressDbOnlineAutoLoad.ensure(
      modeLoader: () async => ActressDbAccessMode.remote,
      entryLoader: () async => null,
      starter: (_) async {
        starterCalled = true;
        return (started: true, ok: true, error: null);
      },
    );
    expect(result.outcome, ActressDbOnlineAutoOutcome.remoteOnly);
    expect(starterCalled, isFalse);
  });

  test('断网兜底：清单落盘缓存，离线出名单', () async {
    final files = buildRemoteFiles();
    final shared = await Directory.systemTemp.createTemp('actress_remote_off');
    var online = true;
    ActressDbRemoteClient client() => ActressDbRemoteClient(
      baseCandidates: [Uri.parse('https://example.test/actress-remote/')],
      cacheDirectoryProvider: () async => shared,
      fetcher: (uri) async {
        if (!online) throw const FormatException('断网');
        final relative = uri.path.split('/actress-remote/').last;
        final bytes = files[relative];
        if (bytes == null) throw const FormatException('404');
        return bytes;
      },
    );
    final first = client();
    await first.warmUp();
    expect((await first.searchActresses('甲')).total, 1);
    // 模拟重启+断网：新客户端只靠清单/分片磁盘缓存。
    online = false;
    final offline = client();
    final manifest = await offline.manifest();
    expect(manifest.version, '20261215slim3test');
    expect(offline.manifestIsStale, isTrue);
    expect((await offline.searchActresses('甲')).total, 1);
  });

  test('库只能走 app：鉴权路优先，拿不到回落公开路', () async {
    final files = buildRemoteFiles();
    final publicFetched = <String>[];
    final authClient = fakeClient(
      files,
      fetched: publicFetched,
      authFetcher: (relative) async => files[relative],
    );
    final manifest = await authClient.manifest();
    expect(manifest.version, '20261215slim3test');
    expect(publicFetched, isEmpty);

    final fallbackFetched = <String>[];
    final fallbackClient = fakeClient(
      files,
      fetched: fallbackFetched,
      authFetcher: (relative) async => null,
    );
    await fallbackClient.manifest();
    expect(fallbackFetched, ['manifest.json']);
  });
}
