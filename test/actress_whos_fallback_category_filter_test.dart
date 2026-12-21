import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/whos_json_index.dart';
import 'package:fqapp/actress/whos_local_library.dart';

/// 兜底取数路的主分类诚实闸（2026-12-02）：未绑 .db 时
/// WhosLocalLibrary 有两条内存兜底路——JSON 模式（本地
/// whos.json / mjv011.json 读进内存）与 asset 模式（随包
/// who's 目录索引）。两条路都没有逐条的主分类数据，此前
/// pageAsync 把调用方给的主分类过滤（videoCategories /
/// videoCategory）整组静默丢掉：只给主分类、没给厂牌的分
/// 类直接回未过滤总流冒充该分类（与火蚁侧同轮查实的同型
/// 病）。修复口径：只给主分类没给厂牌 → 回空（由页面在线
/// 尾段接手或出空态）；给了厂牌 → 维持厂牌内存筛；不带
/// 过滤的总流不受影响。asset 模式另有既定事实：目录作品
/// 主分类只有一个「日本AV」，映射只给「日本AV」时过滤天
/// 然成立、照常出总流。
///
/// 本机无 Dart SDK 时本文件只写不跑（与仓库其余新测同口径）。
void main() {
  WhosLocalWork work(String code) => WhosLocalWork(
    id: code.toLowerCase(),
    title: '标题 $code',
    cover: 'https://example.test/$code.jpg',
    playUrl: 'https://example.test/$code.m3u8',
    code: code,
    brand: WhosLocalWork.brandOfCode(code),
  );

  group('JSON 模式（fromWorks）', () {
    late WhosLocalLibrary library;

    setUp(() {
      library = WhosLocalLibrary.fromWorks([
        work('SSIS-001'),
        work('SSIS-002'),
        work('IPX-001'),
        work('GANA-001'),
      ]);
    });

    test('只给主分类组、没给厂牌：回空，不拿总流顶替', () async {
      final rows = await library.pageAsync(videoCategories: ['国产']);
      expect(rows, isEmpty);
      expect(await library.countForAsync(videoCategories: ['国产']), 0);
    });

    test('只给主分类单值、没给厂牌：回空', () async {
      final rows = await library.pageAsync(videoCategory: '无码');
      expect(rows, isEmpty);
      expect(await library.countForAsync(videoCategory: '无码'), 0);
    });

    test('两个不同的主分类都回空，而不是同一份总流', () async {
      final a = await library.pageAsync(videoCategories: ['国产']);
      final b = await library.pageAsync(videoCategories: ['中文字幕']);
      expect(a, isEmpty);
      expect(b, isEmpty);
    });

    test('映射落空的分类（库里根本没有这类名）同样回空', () async {
      final rows = await library.pageAsync(videoCategories: ['不存在的分类']);
      expect(rows, isEmpty);
    });

    test('不带过滤的总流照常出、翻页真递增不重叠', () async {
      final page1 = await library.pageAsync(page: 1, pageSize: 2);
      final page2 = await library.pageAsync(page: 2, pageSize: 2);
      expect(page1, hasLength(2));
      expect(page2, hasLength(2));
      final ids1 = {for (final w in page1) w.id};
      final ids2 = {for (final w in page2) w.id};
      expect(ids1.intersection(ids2), isEmpty);
      expect(await library.countForAsync(), 4);
    });

    test('给了厂牌：维持厂牌内存筛', () async {
      final rows = await library.pageAsync(brands: ['ssis']);
      expect({for (final w in rows) w.code}, {'SSIS-001', 'SSIS-002'});
    });

    test('厂商标题证据：日期码作品按标题厂商名命中', () async {
      // 一本道/Caribbeancom 作品番号是日期码、厂牌筛不到，
      // 标题带厂商名即归属（素人桶作品同口径）。
      final lib = WhosLocalLibrary.fromWorks([
        WhosLocalWork(
          id: '041323_001',
          title: '1Pondo 一本道 041323_001 真白あむ',
          cover: 'https://example.test/a.jpg',
          playUrl: 'https://example.test/a.m3u8',
          code: '041323_001',
          brand: '',
        ),
        WhosLocalWork(
          id: '022716-106',
          title: '[Caribbeancom-022716_106]カリビアンコム',
          cover: 'https://example.test/b.jpg',
          playUrl: 'https://example.test/b.m3u8',
          code: '022716-106',
          brand: '',
        ),
        work('SSIS-001'),
      ]);
      final pondo = await lib.pageAsync(
        videoCategories: ['日本无码'],
        titleKeywords: ['一本道', '1pondo'],
      );
      expect(pondo.map((w) => w.id), ['041323_001']);
      final carib = await lib.pageAsync(titleKeywords: ['caribbeancom']);
      expect(carib.map((w) => w.id), ['022716-106']);
      expect(await lib.countForAsync(titleKeywords: ['一本道']), 1);
    });

    test('主分类与厂牌都给：闸不开，仍按厂牌筛', () async {
      final rows = await library.pageAsync(
        videoCategories: ['国产'],
        brands: ['gana'],
      );
      expect({for (final w in rows) w.code}, {'GANA-001'});
    });
  });

  group('asset 模式（内置目录索引）', () {
    late WhosLocalLibrary library;

    setUp(() {
      library = WhosLocalLibrary.fromWorks(const []);
      library.useAssetIndexForTest(
        WhosJsonIndex.fromLines(
          catalogLines: const [
            'SSIS-001||标题一||https://example.test/s1.jpg||https://example.test/s1.m3u8',
            'IPX-001||标题二||https://example.test/i1.jpg||https://example.test/i1.m3u8',
            'GANA-001||标题三||https://example.test/g1.jpg||https://example.test/g1.m3u8',
          ],
          mapLines: const ['SSIS-001||女优甲', 'IPX-001||女优甲', 'GANA-001||女优乙'],
        ),
      );
    });

    test('只给别的主分类、没给厂牌：回空，不拿总流顶替', () async {
      final rows = await library.pageAsync(videoCategories: ['国产']);
      expect(rows, isEmpty);
      expect(await library.countForAsync(videoCategories: ['国产']), 0);
    });

    test('只给「日本AV」（目录唯一主分类）：过滤天然成立，照常出总流', () async {
      final rows = await library.pageAsync(videoCategories: ['日本AV']);
      expect(rows, hasLength(3));
      expect(await library.countForAsync(videoCategories: ['日本AV']), 3);
    });

    test('给了厂牌：按厂牌筛', () async {
      final rows = await library.pageAsync(brands: ['ipx']);
      expect({for (final w in rows) w.code}, {'IPX-001'});
    });

    test('不带过滤的总流翻页不重叠', () async {
      final page1 = await library.pageAsync(page: 1, pageSize: 2);
      final page2 = await library.pageAsync(page: 2, pageSize: 2);
      expect(page1, hasLength(2));
      expect(page2, hasLength(1));
      final ids1 = {for (final w in page1) w.id};
      final ids2 = {for (final w in page2) w.id};
      expect(ids1.intersection(ids2), isEmpty);
    });
  });
}
