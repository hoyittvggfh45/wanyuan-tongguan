import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/subtitle_online.dart';

// 字幕库批（2026-12-24 用户令：拿数据库里面的番号和其他
// 相关信息核对字幕、提前把字幕写入数据库）：核对规则、
// 入库往返、预取搜→核→入库、miss 不重复搜。
String _srt(int cues, {int stepSec = 20, String text = '这是中文字幕台词'}) {
  final b = StringBuffer();
  for (var i = 0; i < cues; i++) {
    final start = i * stepSec;
    final end = start + 5;
    String ts(int s) =>
        '${(s ~/ 3600).toString().padLeft(2, '0')}:'
        '${((s % 3600) ~/ 60).toString().padLeft(2, '0')}:'
        '${(s % 60).toString().padLeft(2, '0')},000';
    b.writeln('${i + 1}\n${ts(start)} --> ${ts(end)}\n$text\n');
  }
  return b.toString();
}

class _FakeService extends OnlineSubtitleService {
  _FakeService(this.results, this.contentById);
  final List<OnlineSubtitle> results;
  final Map<String, String> contentById;
  var searches = 0;

  @override
  Future<List<OnlineSubtitle>> searchAll(String keyword) async {
    searches++;
    return results;
  }

  @override
  Future<MountedSubtitle> download(
    OnlineSubtitle sub, {
    String keyword = '',
  }) async {
    final content = contentById[sub.id] ?? '';
    return MountedSubtitle(
      name: sub.label,
      cues: parseSrtCues(content),
      sourceId: 'online:${sub.site.name}:${sub.id}',
      cacheFile: 'fake_${sub.id}.srt',
      contentText: content,
      fileName: '${sub.id}.srt',
    );
  }
}

void main() {
  const info = SubtitleWorkInfo(
    code: 'SSIS-001',
    title: '某标题',
    actresses: ['葵つかさ'],
    releaseDate: '2021-03-05',
    durationMinutes: 120,
    maker: 'S1',
  );

  group('候选核对', () {
    test('番号+女优+年份对上加分放行', () {
      const sub = OnlineSubtitle(
        site: SubtitleSite.xunlei,
        id: '1',
        title: 'SSIS-001 葵つかさ 2021.srt',
        lang: '简体',
        format: 'srt',
        downloadUrl: 'https://x/SSIS-001.srt',
      );
      final r = verifySubtitleCandidate(info, sub);
      expect(r.ok, isTrue);
      expect(r.score, greaterThanOrEqualTo(70));
      expect(r.reasons.join(), contains('番号对上'));
    });

    test('别的番号硬拒', () {
      const sub = OnlineSubtitle(
        site: SubtitleSite.xunlei,
        id: '2',
        title: 'IPX-999.srt',
        lang: '简体',
        format: 'srt',
        downloadUrl: 'https://x/IPX-999.srt',
      );
      expect(verifySubtitleCandidate(info, sub).ok, isFalse);
    });

    test('合成标题不算番号证据但站内命中放行', () {
      const sub = OnlineSubtitle(
        site: SubtitleSite.cat,
        id: '/subs/1/ssis-001-zh-CN.srt',
        title: 'SSIS-001 ssis-001-zh-CN',
        lang: '简体',
        format: 'SRT',
        downloadUrl: 'https://www.subtitlecat.com/subs/1/ssis-001-zh-CN.srt',
      );
      final r = verifySubtitleCandidate(info, sub);
      expect(r.ok, isTrue);
      expect(r.reasons.join(), contains('番号对上')); // 直链真含番号
    });
  });

  group('内容核对', () {
    test('时长对上放行', () {
      // 360 条 × 20 秒 ≈ 120 分钟，与库内时长一致。
      final cues = parseSrtCues(_srt(360));
      expect(verifySubtitleCues(info, cues, lang: '简体').ok, isTrue);
    });

    test('末条与库内时长差太多拒', () {
      final cues = parseSrtCues(_srt(60)); // 约 20 分钟
      final r = verifySubtitleCues(info, cues, lang: '简体');
      expect(r.ok, isFalse);
      expect(r.reasons.join(), contains('对不上'));
    });

    test('残片与假中文拒', () {
      expect(
        verifySubtitleCues(info, parseSrtCues(_srt(5)), lang: '简体').ok,
        isFalse,
      );
      final en = parseSrtCues(_srt(360, text: 'english line here'));
      expect(verifySubtitleCues(info, en, lang: '简体').ok, isFalse);
    });
  });

  test('时长文本解析', () {
    expect(parseSubtitleDurationMinutes('120 分钟'), 120);
    expect(parseSubtitleDurationMinutes('2:05:00'), 125);
    expect(parseSubtitleDurationMinutes(''), 0);
    expect(parseSubtitleDurationMinutes('未知'), 0);
  });

  group('字幕库预取入库', () {
    late MemorySubtitleDbBackend backend;
    setUp(() {
      backend = MemorySubtitleDbBackend();
      SubtitleLibrary.resetForTest(backend);
    });

    test('搜→核对→入库，下次直接从库挂不联网', () async {
      final service = _FakeService(
        const [
          OnlineSubtitle(
            site: SubtitleSite.cat,
            id: 'a',
            title: 'SSIS-001 ssis-001-zh-CN',
            lang: '简体',
            format: 'SRT',
            downloadUrl:
                'https://www.subtitlecat.com/subs/1/ssis-001-zh-CN.srt',
          ),
        ],
        {'a': _srt(360)},
      );
      final mounted = await SubtitleLibrary.prefetch(info, service: service);
      expect(mounted, isNotNull);
      expect(await backend.count(), 1);
      final stored = await SubtitleLibrary.lookup(info);
      expect(stored!.codeDisplay, 'SSIS-001');
      expect(stored.actresses, contains('葵つかさ'));
      expect(stored.verifyNotes, contains('时长对上'));
      // 第二次预取走库，不再搜索。
      final again = await SubtitleLibrary.prefetch(info, service: service);
      expect(again, isNotNull);
      expect(service.searches, 1);
    });

    test('内容核对不过换下一条，全不过记 miss 不重复搜', () async {
      final service = _FakeService(
        const [
          OnlineSubtitle(
            site: SubtitleSite.xunlei,
            id: 'bad',
            title: 'SSIS-001.srt',
            lang: '简体',
            format: 'srt',
            downloadUrl: 'https://x/SSIS-001.srt',
          ),
        ],
        {'bad': _srt(10)},
      );
      expect(await SubtitleLibrary.prefetch(info, service: service), isNull);
      expect(await backend.count(), 0);
      // miss 未过期：再预取不打网络；强制才重搜。
      expect(await SubtitleLibrary.prefetch(info, service: service), isNull);
      expect(service.searches, 1);
      await SubtitleLibrary.prefetch(
        info,
        service: service,
        ignoreMiss: true,
      );
      expect(service.searches, 2);
    });

    test('前缀形番号与正番号同键', () async {
      const prefixed = SubtitleWorkInfo(code: '001SSIS-001');
      final service = _FakeService(
        const [
          OnlineSubtitle(
            site: SubtitleSite.xunlei,
            id: 'a',
            title: 'SSIS-001.srt',
            lang: '简体',
            format: 'srt',
            downloadUrl: 'https://x/SSIS-001.srt',
          ),
        ],
        {'a': _srt(360)},
      );
      await SubtitleLibrary.prefetch(prefixed, service: service);
      expect(await SubtitleLibrary.lookup(info), isNotNull);
    });
  });
}
