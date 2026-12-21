import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:fqapp/services/drama_playback.dart';
import 'package:fqapp/services/drama_site_content.dart';

void main() {
  test('红果镜像分类解析：分类链接取 id 与名，空时用兜底五类', () {
    final parsed = HgtvMirrorContentClient.parseCategories(
      '<a href="/category/real-drama" class="pc-content-type"><span>真人剧</span></a>'
      '<a href="/category/comic-drama" class="pc-content-type"><span>漫剧</span></a>',
    );
    expect(parsed.map((c) => c.id).toList(), ['real-drama', 'comic-drama']);
    expect(parsed.map((c) => c.name).toList(), ['真人剧', '漫剧']);
    expect(
      HgtvMirrorContentClient.parseCategories('<html></html>')
          .map((c) => c.id)
          .toList(),
      ['all', 'real-drama', 'comic-drama', 'ai-drama', 'comic'],
    );
  });

  test('红果镜像卡片解析：去重、有标题才算、封面与集数备注齐全', () {
    final items = HgtvMirrorContentClient.parseCards(
      '<a href="/detail?series_id=123"><p class="pc-title-x">测试剧</p>'
      '<img src="https://example.test/cover.jpg" alt="测试剧封面">'
      '<p class="pc-episode-x">102集</p></a>'
      '<a href="/detail?series_id=123"><p class="pc-title-x">测试剧</p></a>'
      '<a href="/detail?series_id=456"><p class="pc-title-x"></p></a>',
    );
    expect(items.length, 1);
    expect(items.first.id, '123');
    expect(items.first.title, '测试剧');
    expect(items.first.cover, 'https://example.test/cover.jpg');
    expect(items.first.remark, '102集');
  });

  test('红果分类解析：router 数据的 recommendList 成卡片', () {
    final items = HongguoContentClient.parseCatalog(
      '<html><script>window._ROUTER_DATA = {"loaderData":{"category_page":{"recommendList":[{"video_data":{"series_id_str":"123","series_title":"测试剧","series_cover":"https://example.test/cover.jpg","episode_right_text":"全102集"}}],"pagination":{"totalPages":"5"}}}};</script></html>',
    );
    expect(items.length, 1);
    expect(items.first.id, '123');
    expect(items.first.title, '测试剧');
    expect(items.first.remark, '全102集');
    expect(HongguoContentClient.routeForCategory('all'), 'real-drama');
  });

  test('红果播放页解析：video_player_info 的地址列表成线路', () {
    final addresses = HongguoContentClient.parsePlayerAddresses(
      '<html><script>window._ROUTER_DATA = {"loaderData":{"player_page":{"vid":"111","series_id":"123","video_player_info":{"main_url":"https://example.test/v1080.mp4","backup_url":"https://example.test/v720.mp4"}}}};</script></html>',
    );
    expect(addresses, [
      'https://example.test/v1080.mp4',
      'https://example.test/v720.mp4',
    ]);
  });

  test('红果取流：播放页无 video_player_info 时走 fallback-play-info 拿正片，不退 10 秒 360p 预告', () async {
    // 站方改版后播放页只有 protectedPlayback，没有 video_player_info；
    // 旧代码直接退 /video/public/{vid}/360p.mp4，那是 10 秒预告片。
    const playerBody =
        '<html><script>window._ROUTER_DATA = {"loaderData":{"player_(series_id)/(vid)/page":{"protectedPlayback":true,"publicVideoSeo":{"available":true,"durationSeconds":112.407}}}};</script></html>';
    final client = HongguoContentClient(
      MockClient((request) async {
        if (request.url.path.contains('fallback-play-info')) {
          expect(request.method, 'POST');
          expect(
            jsonDecode(request.body)['item_id'],
            '7703410922106145816',
          );
          return http.Response(
            '{"main_url":"https://example.test/full-112s.mp4"}',
            200,
          );
        }
        return http.Response(playerBody, 200);
      }),
    );
    final source = await client.playSource(
      const DramaSiteEpisode(
        videoId: '7703410922106145816',
        title: '第1集',
        seriesId: '7703408432757361688',
      ),
    );
    expect(source.url, 'https://example.test/full-112s.mp4');
    expect(source.variants.map((v) => v.url).toList(), [
      'https://hongguoduanju.com/video/public/7703410922106145816/360p.mp4',
    ]);
  });

  test('红果取流：备用接口也失败时才退 360p 直链', () async {
    final client = HongguoContentClient(
      MockClient((_) async => http.Response('<html></html>', 200)),
    );
    final source = await client.playSource(
      const DramaSiteEpisode(
        videoId: '999',
        title: '第1集',
        seriesId: '123',
      ),
    );
    expect(
      source.url,
      'https://hongguoduanju.com/video/public/999/360p.mp4',
    );
  });

  test('红果详情解析：v1_ 令牌 vid 成选集，杂质条目滤掉', () {
    // 2026-11-28 真网实测形态：vid_list 已换成 v1_ 令牌，且详情只带
    // accessible_episode_cnt 条（此处 3 条）；旧口径只认纯数字会把
    // 整表滤空、详情报「未返回有效分集」导致全站无法播放。
    final detail = HgtvMirrorContentClient.parseDetail(
      '<html><script>window._ROUTER_DATA = {"loaderData":{"detail_page":{"seriesDetail":{"series_id":"7710503618658454553","series_name":"温夜潮湿","series_cover":"https://example.test/cover.jpg","episode_cnt":78,"accessible_episode_cnt":3,"vid_list":["v1_OrVn8y1MeMEceiaS9W_vEwgRLqA","v1_pJI0GeMn7pTPZTxhN0yZHzstMLU","v1_OrVn8y1MeMEceiaS9W_vEwgRLqA","","https://evil.test/x","v1_qf7NIatSkW1hQU3k1Wam-0B-07U"]}}}};</script></html>',
      '7710503618658454553',
    );
    expect(detail.title, '温夜潮湿');
    expect(detail.episodes.map((e) => e.videoId).toList(), [
      'v1_OrVn8y1MeMEceiaS9W_vEwgRLqA',
      'v1_pJI0GeMn7pTPZTxhN0yZHzstMLU',
      'v1_qf7NIatSkW1hQU3k1Wam-0B-07U',
    ]);
    expect(detail.episodes.map((e) => e.title).toList(), ['第1集', '第2集', '第3集']);
  });

  test('红果取流：令牌 vid 走 fallback-play-info 拿正片且不挂 360p 死链', () async {
    final client = HongguoContentClient(
      MockClient((request) async {
        if (request.url.path.contains('fallback-play-info')) {
          expect(jsonDecode(request.body)['item_id'], 'v1_OrVn8y1MeME');
          return http.Response(
            '{"main_url":"https://example.test/full.mp4"}',
            200,
          );
        }
        return http.Response('<html></html>', 200);
      }),
    );
    final source = await client.playSource(
      const DramaSiteEpisode(
        videoId: 'v1_OrVn8y1MeME',
        title: '第1集',
        seriesId: '123',
      ),
    );
    expect(source.url, 'https://example.test/full.mp4');
    expect(source.variants, isEmpty);
  });

  test('红果取流：令牌 vid 两路皆失败时如实报错，不退已 404 的 360p 直链', () async {
    final client = HongguoContentClient(
      MockClient((_) async => http.Response('<html></html>', 200)),
    );
    await expectLater(
      client.playSource(
        const DramaSiteEpisode(
          videoId: 'v1_OrVn8y1MeME',
          title: '第1集',
          seriesId: '123',
        ),
      ),
      throwsStateError,
    );
    final mirror = HgtvMirrorContentClient(
      MockClient((_) async => http.Response('{}', 200)),
    );
    await expectLater(
      mirror.playSource(
        const DramaSiteEpisode(videoId: 'v1_OrVn8y1MeME', title: '第1集'),
      ),
      throwsStateError,
    );
  });

  test('红果取流：数字 vid 先走官方签名阶梯，不碰网页匿名接口', () async {
    var webRequests = 0;
    String? officialVid;
    final client = HongguoContentClient(
      MockClient((_) async {
        webRequests++;
        return http.Response('<html></html>', 200);
      }),
      (videoId) async {
        officialVid = videoId;
        return const DramaPlaySource(
          url: 'https://example.test/official.mp4',
          keyHex: '0123456789abcdef0123456789abcdef',
          variants: [
            DramaPlayVariant(
              name: '720P',
              url: 'https://example.test/official-720.mp4',
              height: 720,
            ),
          ],
        );
      },
    );
    final source = await client.playSource(
      const DramaSiteEpisode(videoId: '123456', title: '第1集', seriesId: '99'),
    );
    expect(officialVid, '123456');
    expect(webRequests, 0);
    expect(source.url, 'https://example.test/official.mp4');
    expect(source.keyHex, '0123456789abcdef0123456789abcdef');
    expect(source.variants.single.height, 720);
  });

  test('红果镜像取流：官方签名失败退网页备用接口，令牌 vid 不撞官方门', () async {
    var officialCalls = 0;
    final mirror = HgtvMirrorContentClient(
      MockClient((request) async {
        expect(request.url.path, contains('fallback-play-info'));
        return http.Response(
          '{"main_url":"https://example.test/web-full.mp4"}',
          200,
        );
      }),
      (_) async {
        officialCalls++;
        throw StateError('official empty');
      },
    );
    final numeric = await mirror.playSource(
      const DramaSiteEpisode(videoId: '123456', title: '第1集'),
    );
    expect(numeric.url, 'https://example.test/web-full.mp4');
    expect(officialCalls, 1);
    final token = await mirror.playSource(
      const DramaSiteEpisode(videoId: 'v1_OrVn8y1MeME', title: '第1集'),
    );
    expect(token.url, 'https://example.test/web-full.mp4');
    expect(officialCalls, 1, reason: 'v1_ 令牌不是官方数字 vid，不应再试官方');
  });

  test('饭果列表与详情解析：搜索结果成卡片，详情分集直链成播放地址', () {
    final items = FanguoContentClient.parseCatalog({
      'result': {
        'elements': [
          {
            'contents': [
              {
                'duanjuVo': {
                  'duanjuId': '999',
                  'title': '饭果测试剧',
                  'coverImageUrl': 'https://example.test/fanguo.jpg',
                  'total': 50,
                },
              },
            ],
          },
        ],
      },
    });
    expect(items.length, 1);
    expect(items.first.id, '999');
    expect(items.first.remark, '共50集');
    final detail = FanguoContentClient.parseDetail({
      'result': {
        'title': '饭果测试剧',
        'coverImageUrl': 'https://example.test/fanguo.jpg',
        'episodeList': [
          {'index': 2, 'playUrl': 'https://example.test/e2.mp4'},
          {'index': 1, 'playUrl': 'https://example.test/e1.mp4'},
        ],
      },
    }, '999');
    expect(detail.episodes.map((e) => e.videoId).toList(), [
      'https://example.test/e1.mp4',
      'https://example.test/e2.mp4',
    ]);
  });

  test('观果列表与详情解析：data 成卡片，清晰度最高那条成播放地址', () {
    final items = GuanguoContentClient.parseCatalog({
      'data': [
        {
          'oneId': '777',
          'title': '观果测试剧',
          'horzPoster': 'https://example.test/guanguo.jpg',
          'episodeCount': 80,
        },
      ],
    });
    expect(items.length, 1);
    expect(items.first.id, '777');
    expect(items.first.remark, '共80集');
    final detail = GuanguoContentClient.parseDetail({
      'title': '观果测试剧',
      'vertPoster': 'https://example.test/guanguo.jpg',
      'data': [
        {
          'playOrder': 1,
          'videoClarityList': [
            {'clarity': 720, 'playUrl': 'https://example.test/g720.mp4'},
            {'clarity': 1080, 'playUrl': 'https://example.test/g1080.mp4'},
          ],
        },
      ],
    }, '777');
    expect(detail.episodes.first.videoId, 'https://example.test/g1080.mp4');
  });

  test('河果列表与详情解析：NEXT_DATA 的书单与章节成卡片选集', () {
    const body =
        '<script id="__NEXT_DATA__" type="application/json">{"props":{"pageProps":{"bookList":[{"bookId":"111","bookName":"河果测试剧","coverWap":"https://example.test/heguo.jpg","totalChapterNum":60}],"bookInfoVo":{"bookId":"111","bookName":"河果测试剧","coverWap":"https://example.test/heguo.jpg"},"chapterList":[{"chapterId":"c1","chapterName":"第1集","chapterNum":1},{"chapterId":"c2","chapterName":"第2集","chapterNum":2}]}}}</script>';
    final props = HeguoContentClient.parsePageProps(body)!;
    expect(HeguoContentClient.parseCatalog(props).first.title, '河果测试剧');
    final detail = HeguoContentClient.parseDetail(props, '111');
    expect(detail.episodes.map((e) => e.videoId).toList(), ['c1', 'c2']);
    expect(
      HeguoContentClient.parseEpisodeUrls(
        '<video src="https://example.test/h1.mp4"></video>',
      ),
      ['https://example.test/h1.mp4'],
    );
  });

  test('星果列表与详情解析：资源编号取卡片，章节嵌套直链成选集', () {
    final items = XingguoContentClient.parseCatalog({
      'data': {
        'datalist': [
          {
            'id': '555',
            'name': '星果测试剧',
            'icon': 'https://example.test/xingguo.jpg',
            'chapterCount': 40,
            'introduction': '简介',
          },
        ],
      },
    });
    expect(items.first.id, '555@简介');
    expect(items.first.remark, '共40集');
    final detail = XingguoContentClient.parseDetail({
      'data': [
        {
          'chapterNum': 1,
          'shortPlayList': [
            {'playUrl': 'https://example.test/x1.mp4'},
          ],
        },
      ],
    }, '555@简介');
    expect(detail.episodes.first.videoId, 'https://example.test/x1.mp4');
  });

  test('猫果列表与详情解析：data.list 成卡片，play_list 直链成选集', () {
    final items = MaoguoContentClient.parseCatalog({
      'data': {
        'list': [
          {
            'playlet_id': '888',
            'title': '猫果测试剧',
            'image_link': 'https://example.test/maoguo.jpg',
            'total_episode_num': 70,
          },
        ],
      },
    });
    expect(items.first.id, '888');
    expect(items.first.remark, '共70集');
    final detail = MaoguoContentClient.parseDetail({
      'data': {
        'title': '猫果测试剧',
        'image_link': 'https://example.test/maoguo.jpg',
        'play_list': [
          {'sort': 1, 'video_url': 'https://example.test/m1.mp4'},
        ],
      },
    }, '888');
    expect(detail.episodes.first.videoId, 'https://example.test/m1.mp4');
  });

  test('芽果列表与详情解析：theater 成卡片，theaters 直链成选集', () {
    final items = YaguoContentClient.parseCatalog({
      'data': {
        'list': [
          {
            'theater': {
              'id': '666',
              'title': '芽果测试剧',
              'cover_url': 'https://example.test/yaguo.jpg',
              'total': 30,
            },
          },
        ],
      },
    });
    expect(items.first.id, '666');
    expect(items.first.remark, '共30集');
    final detail = YaguoContentClient.parseDetail({
      'data': {
        'title': '芽果测试剧',
        'cover_url': 'https://example.test/yaguo.jpg',
        'theaters': [
          {'num': 1, 'son_video_url': 'https://example.test/y1.mp4'},
        ],
      },
    }, '666');
    expect(detail.episodes.first.videoId, 'https://example.test/y1.mp4');
  });

  test('苹果 CMS 列表与详情与播放解析：卡片、选集、player_aaaa 直链', () {
    final items = MaccmsContentClient.parseCatalog(
      '<div class="module-item"><a href="/voddetail/123.html" title="花果测试剧"><img src="/pic.jpg" alt="花果测试剧"></a><span>共40集</span></div>',
      'https://example.test',
    );
    expect(items.length, 1);
    expect(items.first.id, '123');
    expect(items.first.cover, 'https://example.test/pic.jpg');
    final detail = MaccmsContentClient.parseDetail(
      '<h1 class="detail-title">花果测试剧</h1><div class="content__playlist"><a href="/vodplay/123-1-1.html">第1集</a><a href="/vodplay/123-1-2.html">第2集</a></div>',
      '123',
    );
    expect(detail.title, '花果测试剧');
    expect(detail.episodes.length, 2);
    final play = MaccmsContentClient.parsePlayerUrl(
      '<script>var player_aaaa={"url":"aHR0cHM6Ly9leGFtcGxlLnRlc3QvdjEubTN1OA==","from":"x","encrypt":"2"}</script>',
    );
    expect(play, 'https://example.test/v1.m3u8');
  });

  test('苹果 CMS 取流：直链尾部逗号与逗号备线剥掉（花果实测 master.m3u8,）', () async {
    final client = MaccmsContentClient(
      'huaguo',
      'https://example.test',
      MockClient((request) async {
        expect(request.headers['user-agent'], contains('Chrome/131'));
        return http.Response(
          '<script>var player_aaaa={"url":"https://cdn.example.test/master.m3u8,","encrypt":"0"}</script>',
          200,
        );
      }),
    );
    final source = await client.playSource(
      const DramaSiteEpisode(
        videoId: 'https://example.test/play/1.html',
        title: '第1集',
        seriesId: '123',
      ),
    );
    expect(source.url, 'https://cdn.example.test/master.m3u8');
  });

  test('牛果列表与详情解析：解密后 JSON 的卡片与分集链接', () {
    final items = NiuguoContentClient.parseCatalog({
      'data': [
        {
          'vod_id': 575258,
          'vod_name': '牛果样本',
          'vod_pic': 'https://pic.example.cn/a.jpg',
          'vod_remarks': '已完结',
        },
      ],
    });
    expect(items.first.id, '575258');
    expect(items.first.title, '牛果样本');
    final detail = NiuguoContentClient.parseDetail({
      'vod_name': '牛果样本',
      'vod_pic': 'https://pic.example.cn/a.jpg',
      'sources': [
        {
          'episodes': [
            {'name': '第1集', 'url': 'https://example.test/n1'},
          ],
        },
      ],
    }, '575258');
    expect(detail.episodes.first.videoId, 'https://example.test/n1');
    final decrypted = NiuguoContentClient.decryptResponse(
      'd/I5TwIMGn7d1tvbqM7QrLYiBgMkVJQl3Uj3tUEF9dkHfgvV/ZfFVuE/NLhAd/b1XsugnbdQT62TYZ1g2mFMxuXPF1lzAJpoY95A/6hdqSeGpHDrqLnWElFVu7L6e5whh5MKc7AGE7zcLb2WbQS9aXRaTXhzKkNU9JN7lBcmMqmnmeht+inJDlIATllbfw7BY65kYjTkgADlFRZPiRMFBT5h6Zs3DwxyACR2a+KtU8w=',
      '/list?class=&ord',
    );
    expect(decrypted['status'], 0);
  });

  test('黄豆列表与详情解析：rp_ 前缀去后成剧集与按序号分集', () {
    final items = HuangdouContentClient.parseCatalog({
      'data': [
        {
          'id': 'rp_12345',
          'name': '黄豆样本',
          'img_y': 'https://pic.example.cn/y.jpg',
          'episode_count': '30',
        },
      ],
    });
    expect(items.first.id, '12345');
    expect(items.first.remark, '全30集');
    final detail = HuangdouContentClient.parseDetail({
      'data': {
        'name': '黄豆样本',
        'img_y': 'https://pic.example.cn/y.jpg',
        'episodes': [
          {'seq': 2, 'name': '第2集'},
          {'seq': 1, 'name': '第1集'},
        ],
      },
    }, '12345');
    expect(detail.episodes.length, 2);
    expect(detail.episodes.first.videoId, '1');
    expect(detail.episodes.first.seriesId, '12345');
  });

  test('红果搜索解析：search 页的 searchList 成卡片', () {
    const body = '''
<script>window.__ROUTER_DATA__ = {"loaderData":{"search_abc/page":{"isSuccess":true,"query":"样本","searchList":[{"video_data":{"series_id_str":"12345","series_title":"搜索样本剧","series_cover":"https://pic.example.cn/s.jpg","episode_cnt":"20"}}]}}}</script>
''';
    final items = HongguoContentClient.parseSearch(body);
    expect(items.length, 1);
    expect(items.first.id, '12345');
    expect(items.first.title, '搜索样本剧');
    expect(items.first.remark, '共20集');
  });

  test('红果搜索接口解析：/api/search/result 顶层 searchList 成卡片', () {
    // 2026-11-28 真网实测形态：搜索页 SSR 已无数据，结果走 JSON
    // 接口，video_data 字段与旧内嵌数据一致。
    final items = parseHongguoSearchApi(
      '{"searchList":[{"doc_type":23,"name":"温夜潮湿","keyword":"7710503618658454553","video_data":{"series_id":"7710503618658454553","series_title":"温夜潮湿","series_cover":"https://example.test/cover.jpg","episode_cnt":78,"episode_right_text":"全78集"}}],"totalCount":"211","hasMore":true}',
    );
    expect(items.length, 1);
    expect(items.first.id, '7710503618658454553');
    expect(items.first.title, '温夜潮湿');
    expect(items.first.cover, 'https://example.test/cover.jpg');
    expect(items.first.remark, '全78集');
    expect(parseHongguoSearchApi('<html></html>'), isEmpty);
    expect(parseHongguoSearchApi('{"code":"invalid_query"}'), isEmpty);
  });

  test('红果搜索：走接口拿结果，不再依赖已无数据的搜索页', () async {
    final client = HongguoContentClient(
      MockClient((request) async {
        if (request.url.path.contains('/api/search/result')) {
          expect(request.url.queryParameters['query'], '温夜');
          // http.Response(String) 按 latin1 编码、带中文会抛错，
          // 真实响应是 UTF-8 字节，这里按字节构造才与真网同形。
          return http.Response.bytes(
            utf8.encode(
              '{"searchList":[{"keyword":"7710503618658454553","video_data":{"series_id":"7710503618658454553","series_title":"温夜潮湿","episode_right_text":"全78集"}}]}',
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('<html></html>', 200);
      }),
    );
    final items = await client.search('温夜');
    expect(items.length, 1);
    expect(items.first.title, '温夜潮湿');
  });

  test('河果搜索解析：data.bookList 成卡片', () {
    final items = HeguoContentClient.parseSearch({
      'data': {
        'bookList': [
          {
            'bookId': '9988',
            'bookName': '河果搜索样本',
            'coverWap': 'https://pic.example.cn/h.jpg',
            'totalChapterNum': 42,
            'statusDesc': '已完结',
          },
        ],
      },
    });
    expect(items.first.id, '9988');
    expect(items.first.remark, '已完结 共42集');
  });

  test('红果镜像详情解析：router 数据里的 vid_list 成选集', () {
    final detail = HgtvMirrorContentClient.parseDetail(
      '<html><script>window._ROUTER_DATA = {"loaderData":{"detail_page":{"seriesDetail":{"series_id":"123","series_title":"测试剧","series_cover":"https://example.test/cover.jpg","vid_list":["111","222","111"]}}}};</script></html>',
      '123',
    );
    expect(detail.title, '测试剧');
    expect(detail.episodes.map((e) => e.videoId).toList(), ['111', '222']);
    expect(detail.episodes.map((e) => e.title).toList(), ['第1集', '第2集']);
    expect(
      () => HgtvMirrorContentClient.parseDetail('<html></html>', '123'),
      throwsStateError,
    );
  });

  test('红果镜像详情解析：通用列之外的标量原字段进扩展列', () {
    final detail = HgtvMirrorContentClient.parseDetail(
      '<html><script>window._ROUTER_DATA = {"loaderData":{"detail_page":{"seriesDetail":{"series_id":"123","series_title":"测试剧","series_cover":"https://example.test/cover.jpg","series_desc":"简介文字","episode_cnt":42,"series_area":"内地","vid_list":["111"]}}}};</script></html>',
      '123',
    );
    expect(detail.synopsis, '简介文字');
    expect(detail.extra['episode_cnt'], '42');
    expect(detail.extra['series_area'], '内地');
    expect(detail.extra.containsKey('series_desc'), isFalse);
    expect(detail.extra.containsKey('vid_list'), isFalse);
    expect(detail.extra.containsKey('series_title'), isFalse);
  });

  test('红果详情：网页只给前几集时签名全集表定选集，网页补简介', () async {
    final client = HongguoContentClient(
      MockClient((request) async {
        if (request.url.path.contains('video_detail')) {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'code': '0',
                'data': {
                  'video_data': {
                    'series_id_str': '123',
                    'series_title': '测试剧',
                    'series_cover': 'https://example.test/c.jpg',
                    'episode_cnt': 6,
                    'video_list': [
                      for (var i = 1; i <= 6; i++)
                        {
                          'vid': '${1000 + i}',
                          'vid_index': i,
                          'series_id': '123',
                        },
                    ],
                  },
                },
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response.bytes(
          utf8.encode(
            '<html><script>window._ROUTER_DATA = {"loaderData":{"detail_page":{"seriesDetail":{"series_id":"123","series_name":"测试剧","series_intro":"简介文字","episode_cnt":6,"accessible_episode_cnt":2,"vid_list":["v1_aaa111bbb222","v1_ccc333ddd444"]}}}};</script></html>',
          ),
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      }),
    );
    final detail = await client.detail('123');
    expect(detail.episodes.length, 6);
    expect(detail.episodes.last.videoId, '1006');
    expect(detail.episodes.last.title, '第6集');
    expect(detail.synopsis, '简介文字');
  });

  test('红果分类：recommendList 空时卡片 HTML 兜底出列表', () async {
    final client = HongguoContentClient(
      MockClient(
        (_) async => http.Response.bytes(
          utf8.encode(
            '<a href="/detail?series_id=789"><p class="pc-title-x">兜底剧</p>'
            '<img src="https://example.test/c.jpg" alt="兜底剧封面">'
            '<p class="pc-episode-x">全50集</p></a>',
          ),
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        ),
      ),
    );
    final page = await client.catalog('real-drama', 1);
    expect(page.items.length, 1);
    expect(page.items.first.id, '789');
    expect(page.items.first.title, '兜底剧');
  });

  test('红果镜像详情：网页只给前几集时签名全集表定选集，网页补简介', () async {
    final client = HgtvMirrorContentClient(
      MockClient((request) async {
        if (request.url.path.contains('video_detail')) {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'code': '0',
                'data': {
                  'video_data': {
                    'series_id_str': '123',
                    'series_title': '测试剧',
                    'series_cover': 'https://example.test/c.jpg',
                    'episode_cnt': 6,
                    'video_list': [
                      for (var i = 1; i <= 6; i++)
                        {
                          'vid': '${1000 + i}',
                          'vid_index': i,
                          'series_id': '123',
                        },
                    ],
                  },
                },
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response.bytes(
          utf8.encode(
            '<html><script>window._ROUTER_DATA = {"loaderData":{"detail_page":{"seriesDetail":{"series_id":"123","series_name":"测试剧","series_intro":"简介文字","episode_cnt":6,"accessible_episode_cnt":2,"vid_list":["v1_aaa111bbb222","v1_ccc333ddd444"]}}}};</script></html>',
          ),
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      }),
    );
    final detail = await client.detail('123');
    expect(detail.episodes.length, 6);
    expect(detail.episodes.last.videoId, '1006');
    expect(detail.episodes.last.title, '第6集');
    expect(detail.synopsis, '简介文字');
  });
}
