import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/video_page.dart';
import 'package:fqapp/services/source_registry.dart';

SourceEntry _entry({
  required String id,
  required String name,
  Map<String, Object?> extra = const {},
}) {
  return SourceEntry(
    id: id,
    name: name,
    kind: SourceKind.pyImport,
    address: '$id.addr',
    detail: '',
    extra: extra,
  );
}

const _novelPy = '''
class Spider:
    def detailContent(self, ids):
        payload = "title,content"
        return {"list": [{"vod_play_from": "阅读", "vod_play_url": "正片\$novel://" + payload}]}
''';

const _comicPy = '''
class Spider:
    def detailContent(self, ids):
        imgs = ["http://x/1.jpg", "http://x/2.jpg"]
        return {"list": [{"vod_play_from": "查看", "vod_play_url": "查看\$pics://" + "&&".join(imgs)}]}
''';

const _audioPy = '''
class Spider:
    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "url": "http://x/audio_url.mp3", "header": {}}
''';

const _audioFieldPy = '''
class Spider:
    def detailContent(self, ids):
        return {"list": [{"audio_url": "http://x/play?id=1"}]}
''';

const _videoPy = '''
class Spider:
    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "url": "http://x/stream.m3u8", "header": {}}
''';

const _mixedPy = '''
class Spider:
    def detailContent(self, ids):
        return {"list": [
            {"vod_play_from": "在线播放", "vod_play_url": "正片\$http://x/v.m3u8"},
            {"vod_play_from": "阅读", "vod_play_url": "正片\$novel://payload"},
        ]}
''';

void main() {
  test('py 自动分类：小说、漫画、听书各归其类', () {
    expect(detectPyContentType(_novelPy), ContentType.novel);
    expect(detectPyContentType(_comicPy), ContentType.comic);
    expect(detectPyContentType(_audioPy), ContentType.audio);
    expect(detectPyContentType(_audioFieldPy), ContentType.audio);
  });

  test('py 自动分类：明确视频判视频，混站、无标记判不出', () {
    // 判据 v3（2026-12-20 影视区导入小说py没自动分流）：
    // 纯视频取流字面量是明确视频，在小说区导入也要分流
    // 进影视区，不能再回 null 靠入口区钉住。
    expect(detectPyContentType(_videoPy), ContentType.video);
    expect(detectPyContentType(_mixedPy), isNull);
    expect(detectPyContentType('$_novelPy$_comicPy'), isNull);
    expect(detectPyContentType(''), isNull);
    expect(detectPyContentType('class Spider:\n    pass\n'), isNull);
  });

  test('py 书源分类扩充：显式标记不被音频字面量顶掉、无标记靠分类词', () {
    // novel:// + 朗读 .mp3 字面量：旧口径判 mixed 进不了阅读区。
    expect(
      detectPyContentType('$_novelPy\n# tts http://x/a.mp3\n'),
      ContentType.novel,
    );
    expect(
      detectPyContentType('$_comicPy\n# bgm http://x/a.mp3\n'),
      ContentType.comic,
    );
    // 没写 novel:// 的 py 书源：正文裸文本回 player、分类是小说。
    expect(
      detectPyContentType(
        'class Spider:\n    def homeContent(self, filter):\n'
        '        return {"class": [{"type_name": "玄幻小说"}]}\n',
      ),
      ContentType.novel,
    );
    expect(detectPyContentType('type_name = "有声小说"'), ContentType.audio);
    expect(detectPyContentType('type_name = "漫画"'), ContentType.comic);
    // 影视蜘蛛带视频字面量不被小说词误判。
    expect(detectPyContentType('小说改编 http://x/v.m3u8'), isNull);
  });

  test('py 自动分类：大写视频扩展名同样认作视频', () {
    expect(detectPyContentType('url = "http://x/V.M3U8"'), ContentType.video);
  });

  test('py 自动分类：分类前缀单型与 novel 标记不被视频字面量顶掉', () {
    // 截图同形：分类全「小说·」、源码带 .m3u8 兜底字面量。
    expect(
      detectPyContentType(
        'class Spider:\n'
        '    def homeContent(self, filter):\n'
        '        return {"class": [{"type_name": "小说·校园言情"},'
        ' {"type_name": "小说·都市言情"}]}\n'
        '    def playerContent(self, flag, id, vipFlags):\n'
        '        return {"parse": 0, "url": "novel://x",'
        ' "fallback": "http://x/a.m3u8"}\n',
      ),
      ContentType.novel,
    );
    expect(
      detectPyContentType('$_novelPy\n# fallback http://x/a.m3u8\n'),
      ContentType.novel,
    );
    // 多前缀混合源判不出，交导入区落位、分类条分流。
    expect(
      detectPyContentType('type_name = "comic·全部"\ntype_name = "novel·全部"'),
      isNull,
    );
    // 落位合并：明确类型优先入口区，判不出落入口区。
    expect(
      resolveImportContentType(
        detected: ContentType.novel,
        importZone: ContentType.video,
      ),
      ContentType.novel,
    );
    expect(
      resolveImportContentType(detected: null, importZone: ContentType.video),
      ContentType.video,
    );
    expect(resolveImportContentType(detected: null), ContentType.mixed);
  });

  test('影视列表：小说、漫画、听书 py 不列，视频与综合列', () {
    final entries = [
      _entry(id: 'py:novel', name: '小说站', extra: {'contentType': 'novel'}),
      _entry(id: 'py:comic', name: '漫画站', extra: {'contentType': 'comic'}),
      _entry(id: 'py:audio', name: '听书站', extra: {'contentType': 'audio'}),
      _entry(id: 'py:mixed', name: '综合站', extra: {'contentType': 'mixed'}),
      _entry(id: 'py:video', name: '视频站', extra: {'contentType': 'video'}),
    ];
    expect(videoPagePlayableSites(entries).map((e) => e.id), [
      'py:mixed',
      'py:video',
    ]);
  });
}
