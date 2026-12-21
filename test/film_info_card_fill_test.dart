// 详情信息卡补全（2026-12-12）：JavBus 网页资料解析、
// 有码/无码判定、JavDB 全空时 JavBus 填位（演员/导演/
// 厂商/日期/类别齐，信息卡不再只剩番号）。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_javbus_web.dart';
import 'package:fqapp/actress/actress_javdb_api.dart';
import 'package:fqapp/services/film_detail_fill.dart';

const _javbusHtml = '''
<html><body>
<div class="movie">
<a class="bigImage" href="/pics/cover/nima083_b.jpg"><img src="/pics/cover/nima083.jpg"></a>
<div class="info">
<p><span class="header">識別碼:</span> <span style="color:#CC0000;">NIMA-083</span></p>
<p><span class="header">發行日期:</span> 2025-06-13</p>
<p><span class="header">長度:</span> 135分鐘</p>
<p><span class="header">導演:</span> <a href="/director/abc">导演甲</a></p>
<p><span class="header">製作商:</span> <a href="/studio/xyz">制作商甲</a></p>
<p><span class="header">發行商:</span> <a href="/label/xyz">发行商甲</a></p>
<p><span class="header">系列:</span> <a href="/series/xyz">系列甲</a></p>
<p><span class="header">類別:</span>
<a href="/genre/1">剧情</a> <a href="/genre/2">人妻</a></p>
<p class="star-show"><span class="header">演員</span>:</p>
<p><span class="genre"><a href="/star/1">演员甲</a></span>
<span class="genre"><a href="/star/2">演员乙</a></span></p>
</div></div>
<div id="sample-waterfall">
<a class="sample-box" href="https://img.example/s1.jpg"></a>
<a class="sample-box" href="https://img.example/s2.jpg"></a>
</div>
</body></html>
''';

void main() {
  group('JavBus 资料解析', () {
    test('信息块全字段（繁体标签）', () {
      final info = javbusInfoOf(_javbusHtml);
      expect(info.releaseDate, '2025-06-13');
      expect(info.durationText, '135 分钟');
      expect(info.director, '导演甲');
      expect(info.maker, '制作商甲');
      expect(info.publisher, '发行商甲');
      expect(info.series, '系列甲');
      expect(info.genres, ['剧情', '人妻']);
      expect(info.cover, 'https://www.javbus.com/pics/cover/nima083_b.jpg');
      expect(info.stills.length, 2);
    });

    test('演员链接组（演員标签后段落）', () {
      final info = javbusInfoOf(_javbusHtml);
      expect(info.cast, ['演员甲', '演员乙']);
    });

    test('空页回空不编造', () {
      expect(javbusInfoOf('<html></html>').isEmpty, isTrue);
    });

    test('查不到番号回首页导航不冒充类别（国产无字幕）', () {
      // JavBus 顶部导航整排：此前裸找「類別」把导航当类别，
      // 8k 国产作品详情冒出字幕等一排菜单词。
      const navHtml = '''
<html><body><nav>
<a href="/">首頁</a><a href="/genre">有碼類別</a>
<a href="/uncensored/genre">無碼類別</a><a href="/actresses">有碼女優</a>
<a href="/uncensored/actresses">無碼女優</a><a href="/western">歐美</a>
<a href="/hd">高清</a><a href="/subtitle">字幕</a>
<a href="/en">English</a><a href="/ja">日本語</a>
<a href="/ko">한국의</a><a href="/zh">中文</a>
</nav></body></html>''';
      final info = javbusInfoOf(navHtml);
      expect(info.isEmpty, isTrue);
      expect(info.genres, isEmpty);
    });

    test('已落盘导航污染标签清洗、真类别保留', () {
      expect(
        cleanActressDetailTags(const [
          '国产视频',
          '有碼類別', '無碼類別', '有碼女優', '無碼女優', '歐美',
          '高清', '字幕', 'English', '日本語', '한국의', '中文', '首頁',
        ]),
        ['国产视频'],
      );
      // 单独真类别不误杀。
      expect(cleanActressDetailTags(const ['字幕', '高清']), ['字幕', '高清']);
    });

    test('脏标签清洗、真标签保留（标签标记核查）', () {
      expect(
        cleanActressDetailTags(const [
          '中文字幕', '061224-001', '2:24:34', '123456', '120分钟',
          '3P', '4K', '69', '制服',
        ]),
        ['中文字幕', '3P', '4K', '69', '制服'],
      );
      expect(isDirtyActressTag('070324-001'), isTrue);
      expect(isDirtyActressTag('20:13'), isTrue);
      expect(isDirtyActressTag('高清'), isFalse);
    });

    test('8k 内部编号识别', () {
      expect(isInternal8kCode('8K-5610679'), isTrue);
      expect(isInternal8kCode('8k-123'), isTrue);
      expect(isInternal8kCode('MIMK-267'), isFalse);
      expect(isInternal8kCode(''), isFalse);
    });
  });

  group('有码/无码判定', () {
    test('日期番号/厂商全名/FC2 是无码', () {
      expect(censorVerdictOf('092926-001'), '无码');
      expect(censorVerdictOf('CARIBBEANCOM-092926-001'), '无码');
      expect(censorVerdictOf('1PONDO-092226_001'), '无码');
      expect(censorVerdictOf('FC2-PPV-1234567'), '无码');
    });

    test('标准番号有资料才判有码，只有番号不硬判', () {
      expect(censorVerdictOf('NIMA-083'), '');
      expect(
        censorVerdictOf(
          'NIMA-083',
          fill: const FilmDetailFill(maker: '制作商甲'),
        ),
        '有码',
      );
      expect(censorVerdictOf(''), '');
      expect(censorVerdictOf('国产自拍'), '');
    });
  });

  group('补全链 JavBus 填位', () {
    test('JavDB 全空、本地库未收时 JavBus 补齐信息卡字段', () async {
      final fill = await fillFilmDetailByCode(
        code: 'NIMA-083',
        javdbClient: JavdbApiClient(
          fetch: (url) async => throw Exception('javdb banned'),
        ),
        dbHandle: (request) async => {'ok': false, 'error': '未导入'},
        onewkFetch: (url) async => '',
        stillsWebFetch: (url) async =>
            url.contains('javbus') ? _javbusHtml : '',
        javlibraryFetch: (url) async => '',
      );
      expect(fill.code, 'NIMA-083');
      expect(fill.releaseDate, '2025-06-13');
      expect(fill.durationText, '135 分钟');
      expect(fill.director, '导演甲');
      expect(fill.maker, '制作商甲');
      expect(fill.publisher, '发行商甲');
      expect(fill.tags, ['剧情', '人妻']);
      expect(censorVerdictOf(fill.code, fill: fill), '有码');
    });

    test('R18.dev 真形回包补齐（JavDB/JavBus 都取不到时）', () async {
      // 2026-12-12 真网实测 NIMA-083 回包形状（扁平）。
      const r18Body =
          '{"actresses":[{"name":"Kanna Misaki"}],'
          '"categories":[{"name":"Female Teacher"}],'
          '"director":"Kitorune Kawaguchi",'
          '"images":{"jacket_image":{"large":" ",'
          '"large2":"https://pics.dmm.co.jp/digital/video/nima00083/nima00083pl.jpg"}},'
          '"label":{"name":"Nikuman"},"maker":{"name":"Fitch"},'
          '"release_date":"2026-09-11","runtime_minutes":125,'
          '"series":null,"title":"Live-Action Version"}';
      final fill = await fillFilmDetailByCode(
        code: 'NIMA-083',
        javdbClient: JavdbApiClient(
          fetch: (url) async => throw Exception('javdb banned'),
        ),
        dbHandle: (request) async => {'ok': false, 'error': '未导入'},
        onewkFetch: (url) async => '',
        stillsWebFetch: (url) async =>
            url.contains('r18.dev') ? r18Body : '',
        javlibraryFetch: (url) async => '',
      );
      expect(fill.cast.map((c) => c.name), ['Kanna Misaki']);
      expect(fill.director, 'Kitorune Kawaguchi');
      expect(fill.maker, 'Fitch');
      expect(fill.publisher, 'Nikuman');
      expect(fill.releaseDate, '2026-09-11');
      expect(fill.durationText, '125 分钟');
      expect(fill.tags, ['Female Teacher']);
      expect(fill.cover, contains('nima00083pl.jpg'));
    });

    test('JavDB 有资料时优先 JavDB，JavBus 不覆盖', () async {
      String envelope(Object? data) =>
          jsonEncode({'success': 1, 'data': data});
      final fill = await fillFilmDetailByCode(
        code: 'NIMA-083',
        javdbClient: JavdbApiClient(
          fetch: (url) async {
            if (url.contains('/magnets')) {
              return envelope({'magnets': const []});
            }
            if (url.contains('api/v4/movies/')) {
              return envelope({
                'movie': {
                  'score': '8.0',
                  'director_name': 'JavDB导演',
                  'maker_name': 'JavDB制作商',
                  'actors': [
                    {'name': 'JavDB演员', 'avatar_url': ''},
                  ],
                },
              });
            }
            return envelope({
              'movies': [
                {
                  'id': 'm1',
                  'number': 'NIMA-083',
                  'release_date': '2025-06-13',
                  'duration': 135,
                },
              ],
            });
          },
        ),
        dbHandle: (request) async => {'ok': false, 'error': '未导入'},
        onewkFetch: (url) async => '',
        stillsWebFetch: (url) async =>
            url.contains('javbus') ? _javbusHtml : '',
        javlibraryFetch: (url) async => '',
      );
      expect(fill.director, 'JavDB导演');
      expect(fill.maker, 'JavDB制作商');
      expect(fill.cast.map((c) => c.name), ['JavDB演员']);
      // JavDB 没给的发行商由 JavBus 补位（不拿半套停）。
      expect(fill.publisher, '发行商甲');
    });
  });
}
