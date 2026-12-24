import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/subtitle_online.dart';

void main() {
  group('assrt 搜索解析', () {
    test('标题/版本/格式/语言/下载直链', () {
      const html = '''
<div class="subitem"><div class="sublist_box_title"><span>
<a class="introtitle" target="_blank" title="流浪地球2 (2023)" href="/xml/sub/715/715932.xml">流浪地球2</a>
</span></div><div id="sublist_div"><div id="meta_top">
<span>版本：<b>流浪地球2国配特效字幕.</b></span></div>
<span>格式： Subrip(srt)</span><span>语言：简&nbsp;繁</span>
<a href="#" id="downsubbtn" onclick="javascript:location.href='/download/715932/xx.zip';return false;">下载</a>
</div></div>''';
      final results = parseAssrtSearch(html);
      expect(results, hasLength(1));
      final sub = results.single;
      expect(sub.site, SubtitleSite.assrt);
      expect(sub.id, '715932');
      expect(sub.title, '流浪地球2 (2023)');
      expect(sub.release, contains('国配特效'));
      expect(sub.format, contains('srt'));
      expect(sub.downloadUrl, 'https://assrt.net/download/715932/xx.zip');
    });
  });

  group('subhd 搜索解析', () {
    test('卡片标题/版本/语言/格式', () {
      const html = '''
<div class="float-start f16 fw-bold">
<a class="link-dark align-middle" href='/a/s6NSZ8' target="_blank">流浪地球2</a></div>
<div class="view-text"><a href='/a/s6NSZ8' class='link-dark'>
The.Wandering.Earth.2.2023.1080p.BluRay.x264</a></div>
<div class="text-truncate py-2 f11">
<span class="p-1 fw-bold">简体</span>
<span class="p-1 text-secondary">ASS</span></div>''';
      final results = parseSubhdSearch(html);
      expect(results, hasLength(1));
      final sub = results.single;
      expect(sub.id, 's6NSZ8');
      expect(sub.title, '流浪地球2');
      expect(sub.release, contains('Wandering'));
      expect(sub.lang, '简体');
      expect(sub.format, 'ASS');
    });
  });

  group('zimuku 搜索解析', () {
    test('detail 链接', () {
      const html = '<a href="/detail/12345.html" target="_blank">流浪地球2 简体</a>';
      final results = parseZimukuSearch(html);
      expect(results.single.id, '12345');
      expect(results.single.downloadUrl, 'https://zimuku.org/dld/12345.html');
    });
  });

  group('cue 解析', () {
    test('srt', () {
      final cues = parseSrtCues(
        '1\n00:00:01,000 --> 00:00:03,500\n你好\n世界\n\n'
        '2\n00:00:04,000 --> 00:00:05,000\n<i>第二句</i>\n',
      );
      expect(cues, hasLength(2));
      expect(cues[0].start, const Duration(seconds: 1));
      expect(cues[0].text, '你好\n世界');
      expect(cues[1].text, '第二句');
    });

    test('ass 按 Format 字段序', () {
      final cues = parseAssCues(
        '[Events]\n'
        'Format: Layer, Start, End, Style, Name, MarginL, MarginR, '
        'MarginV, Effect, Text\n'
        'Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,'
        '{\\pos(1,2)}你好,世界\\N第二行\n',
      );
      expect(cues, hasLength(1));
      expect(cues.single.text, '你好,世界\n第二行');
      expect(cues.single.end, const Duration(seconds: 3));
    });
  });

  group('解包挑选', () {
    test('zip 里简体优先', () {
      final archive = Archive()
        ..addFile(ArchiveFile.string('movie.cht.srt', '繁'))
        ..addFile(ArchiveFile.string('movie.chs.srt', '简'))
        ..addFile(ArchiveFile.string('readme.txt', 'x'));
      final bytes = ZipEncoder().encode(archive);
      final picked = pickSubtitleFromPack(bytes, 'sub.zip');
      expect(picked.name, 'movie.chs.srt');
    });

    test('rar 明说不能直解', () {
      expect(
        () => pickSubtitleFromPack([0x52, 0x61, 0x72, 0x21], 'a.rar'),
        throwsA(isA<SubtitlePackException>()),
      );
    });

    test('裸 srt 直认', () {
      final picked = pickSubtitleFromPack(utf8.encode('x'), 'a.srt');
      expect(picked.name, 'a.srt');
    });
  });

  group('挂载渲染', () {
    test('textAt 含延迟与开关', () {
      const mounted = MountedSubtitle(
        name: 't',
        cues: [SubtitleCue(Duration(seconds: 1), Duration(seconds: 3), '一句')],
        delayMs: 500,
      );
      expect(mounted.textAt(const Duration(milliseconds: 1200)), '');
      expect(mounted.textAt(const Duration(seconds: 2)), '一句');
      expect(mounted.textAt(const Duration(seconds: 4)), '');
      expect(
        mounted.copyWith(enabled: false).textAt(const Duration(seconds: 2)),
        '',
      );
    });
  });

  group('自动字幕', () {
    test('关键词：番号优先、标题清洗', () {
      expect(AutoSubtitle.keywordForTitle('SSIS-123 女优名'), 'SSIS-123');
      expect(AutoSubtitle.keywordForTitle('abc123'), 'ABC-123');
      expect(AutoSubtitle.keywordForTitle('流浪地球2 第1集 1080P'), '流浪地球2');
      expect(AutoSubtitle.keywordForTitle('  '), '');
    });

    test('挑最佳：简体 srt 优先于繁体 rar', () {
      const results = [
        OnlineSubtitle(
          site: SubtitleSite.subhd,
          id: 'a',
          title: '流浪地球2',
          lang: '繁体',
          format: 'RAR',
        ),
        OnlineSubtitle(
          site: SubtitleSite.assrt,
          id: 'b',
          title: '流浪地球2',
          lang: '简体',
          format: 'SRT',
        ),
        OnlineSubtitle(
          site: SubtitleSite.zimuku,
          id: 'c',
          title: '别的片',
          lang: '简体',
          format: 'ASS',
        ),
      ];
      expect(AutoSubtitle.pickBest(results, '流浪地球2')?.id, 'b');
      final ranked = AutoSubtitle.rankedCandidates(results, '流浪地球2');
      expect(ranked.map((e) => e.id).toList(), ['b', 'c', 'a']);
      expect(AutoSubtitle.pickBest(const [], 'x'), isNull);
    });

    test('缓存索引编解码', () {
      final index = {'SSIS-123': 'assrt_1_a.srt', '流浪地球2': 'subhd_2_b.ass'};
      final raw = AutoSubtitle.cacheIndexEncode(index);
      expect(AutoSubtitle.cacheIndexDecode(raw), index);
      expect(AutoSubtitle.cacheIndexDecode(null), isEmpty);
      expect(AutoSubtitle.cacheIndexDecode('坏数据'), isEmpty);
    });
  });

  group('番号字幕源', () {
    test('番号判定', () {
      expect(isJavCodeKeyword('SSIS-001'), isTrue);
      expect(isJavCodeKeyword('流浪地球2'), isFalse);
    });

    test('迅雷解析按番号过滤模糊命中', () {
      const json =
          '{"code":0,"data":['
          '{"cid":"a","url":"https://x/SSIS-001.srt","ext":"srt",'
          '"name":"SSIS-001.srt","languages":["简体"]},'
          '{"cid":"b","url":"https://x/SS-25-1.ass","ext":"ass",'
          '"name":"SS-25-1.ass","languages":["繁体"]}]}';
      final results = parseXunleiSearch(json, 'SSIS-001');
      expect(results, hasLength(1));
      expect(results.single.lang, '简体');
    });

    test('字幕猫搜索/详情解析', () {
      expect(
        parseCatSearchPages('<a href="subs/1707/ssis-001-zhTW.html">x</a>'),
        ['subs/1707/ssis-001-zhTW.html'],
      );
      final detail = parseCatDetail(
        '<a href="/subs/1750/ssis-001-zhTW-zh-CN.srt">简</a>'
            '<a href="/subs/1707/ssis-001-zhTW-en.srt">en</a>',
        'SSIS-001',
      );
      expect(detail, hasLength(2));
      expect(detail.first.lang, '简体');
      expect(
        detail.first.downloadUrl,
        'https://www.subtitlecat.com/subs/1750/ssis-001-zhTW-zh-CN.srt',
      );
    });

    test('AVSub 搜索/详情解析', () {
      const search =
          '<a href="/movie2872/ssis-001--aoi-2021">x</a>'
          '<a href="/movie1/other-999">y</a>';
      expect(parseAvsubSearchMovies(search, 'SSIS-001'), [
        '/movie2872/ssis-001--aoi-2021',
      ]);
      final detail = parseAvsubDetail(
        '<a href="/movie2872/ssis-001--aoi-2021/subtitles/zh/111">中</a>'
            '<a href="/movie2872/ssis-001--aoi-2021/subtitles/en/4765">en</a>',
        'SSIS-001',
      );
      expect(detail, hasLength(2));
      expect(detail.first.lang, '简体');
      expect(detail.first.id, '111');
    });

    test('JavSub 搜索解析按番号核对', () {
      // 番号真出现在链接周边才收，别片条目丢弃（2026-12-24
      // 用户令拿番号核对字幕）。
      final results = parseJavsubSearch(
        '<div><a href="/subtitles/abc123">SSIS-001 中文字幕</a></div>'
        '<div><a href="/subtitle/def">OTHER-999 字幕</a></div>',
        'SSIS-001',
      );
      expect(results, hasLength(1));
      expect(results.first.site, SubtitleSite.javsub);
      expect(results.first.id, '/subtitles/abc123');
    });

    test('挑最佳：番号简体猫源优先英文 AVSub', () {
      const results = [
        OnlineSubtitle(
          site: SubtitleSite.avsub,
          id: '1',
          title: 'SSIS-001 [EN]',
          lang: '英文',
          format: 'SRT',
        ),
        OnlineSubtitle(
          site: SubtitleSite.cat,
          id: '2',
          title: 'SSIS-001 zh-CN',
          lang: '简体',
          format: 'SRT',
        ),
      ];
      expect(AutoSubtitle.pickBest(results, 'SSIS-001')?.id, '2');
    });
  });
}
