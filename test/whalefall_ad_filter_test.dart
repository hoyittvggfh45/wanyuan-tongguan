import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/whalefall_ad_filter.dart';

String seg(String url, String dur) => '#EXTINF:$dur,\n$url';

String playlist(List<String> body) =>
    '#EXTM3U\n#EXT-X-TARGETDURATION:10\n${body.join('\n')}\n#EXT-X-ENDLIST\n';

List<String> mainSegs(int n, {String dur = '6.000', int start = 0}) => [
  for (var i = start; i < start + n; i++)
    seg(
      'https://cdn.example.com/v/seg${i.toString().padLeft(4, '0')}.ts',
      dur,
    ),
];

void main() {
  group('鲸落式智能去广告五级流水', () {
    test('标记级：CUE区间与广告URI段删，正片全留', () {
      final text = playlist([
        ...mainSegs(5),
        '#EXT-X-CUE-OUT:15',
        seg('https://x.example.com/a1.ts', '5.000'),
        seg('https://x.example.com/a2.ts', '5.000'),
        '#EXT-X-CUE-IN',
        seg('https://cdn.example.com/preroll/seg.ts', '5.000'),
        ...mainSegs(5, start: 5),
      ]);
      final r = whalefallPurify(text);
      expect(r.removedTs, 3);
      expect(r.text, isNot(contains('CUE-OUT')));
      expect(r.text, contains('seg0009.ts'));
    });

    test('少数派URL级：异host贴片2段删', () {
      final text = playlist([
        seg('https://other.example.net/ads2/p1.ts', '5.000'),
        seg('https://other.example.net/ads2/p2.ts', '5.000'),
        ...mainSegs(20),
      ]);
      final r = whalefallPurify(text);
      expect(r.removedTs, 2);
      expect(r.text, isNot(contains('other.example.net')));
    });

    test('精度级：EXTINF精度全异短块删', () {
      final text = playlist([
        ...mainSegs(20),
        '#EXT-X-DISCONTINUITY',
        for (var i = 0; i < 3; i++)
          seg('https://cdn.example.com/v/seg010$i.ts', '5.5'),
        '#EXT-X-DISCONTINUITY',
        ...mainSegs(5, start: 20),
      ]);
      final r = whalefallPurify(text);
      expect(r.removedTs, 3);
      expect(r.logs.join(), contains('precision'));
    });

    test('帧率级：25帧指纹短块混在30帧正片里删', () {
      final text = playlist([
        ...mainSegs(20, dur: '5.033'),
        '#EXT-X-DISCONTINUITY',
        for (var i = 0; i < 3; i++)
          seg('https://cdn.example.com/v/seg020$i.ts', '5.040'),
        '#EXT-X-DISCONTINUITY',
        ...mainSegs(5, dur: '5.033', start: 20),
      ]);
      final r = whalefallPurify(text);
      expect(r.removedTs, 3);
      expect(r.logs.join(), contains('framerate'));
    });

    test('短块级：DISCONTINUITY异host短块删', () {
      final text = playlist([
        ...mainSegs(20),
        '#EXT-X-DISCONTINUITY',
        for (var i = 0; i < 4; i++)
          seg('https://other.example.net/p$i.ts', '2.000'),
        '#EXT-X-DISCONTINUITY',
        ...mainSegs(5, start: 20),
      ]);
      final r = whalefallPurify(text);
      expect(r.removedTs, 4);
      expect(r.text, isNot(contains('other.example.net')));
    });

    test('保守档只跑标记级，精度块不删', () {
      final text = playlist([
        ...mainSegs(20),
        '#EXT-X-DISCONTINUITY',
        for (var i = 0; i < 3; i++)
          seg('https://cdn.example.com/v/seg010$i.ts', '5.5'),
        '#EXT-X-DISCONTINUITY',
        ...mainSegs(5, start: 20),
      ]);
      final r = whalefallPurify(
        text,
        strength: AdCleanStrength.conservative,
      );
      expect(r.removedTs, 0);
    });

    test('安全闸：删过半整单回原清单', () {
      final text = playlist([
        for (var i = 0; i < 6; i++)
          seg('https://cdn.example.com/preroll/a$i.ts', '5.000'),
        ...mainSegs(4),
      ]);
      final r = whalefallPurify(text);
      expect(r.removedTs, 0);
      expect(r.text, text);
    });

    test('正常清单不误删', () {
      final text = playlist(mainSegs(30));
      final r = whalefallPurify(text);
      expect(r.removedTs, 0);
    });
  });
}
