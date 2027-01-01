// 播放链接时效判定（2027-01-01 详情页到期显示）：附属表
// expires_at / URL e 参数（秒/毫秒）/ play_from 文案三路、
// 多线路取最近、无时效共存、已过期与 30 天内提醒。
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/actress/play_url_expiry.dart';

void main() {
  group('单条判定三路', () {
    test('附属表 expires_at 日期文本', () {
      final r = playUrlExpiryOf(
        url: 'https://cdn.example.com/a.m3u8',
        source: 'GetAV 1080P',
        metaExpiresAt: '2028-12-17',
      );
      expect(r.expiresAt, DateTime(2028, 12, 17));
      expect(r.noExpiry, isFalse);
    });

    test('附属表优先于文案', () {
      final r = playUrlExpiryOf(
        url: 'https://cdn.example.com/a.m3u8',
        source: 'GetAV 1080P·2030-01-01到期',
        metaExpiresAt: '2028-12-17 00:00:00',
      );
      expect(r.expiresAt, DateTime(2028, 12, 17));
    });

    test('URL e 参数秒级时间戳', () {
      const e = 1860638400;
      final r = playUrlExpiryOf(
        url: 'https://cdn.example.com/a.m3u8?e=$e&sign=abc',
        source: '',
      );
      final dt = DateTime.fromMillisecondsSinceEpoch(e * 1000);
      expect(r.expiresAt, DateTime(dt.year, dt.month, dt.day));
    });

    test('URL e 参数毫秒级时间戳与秒级同日', () {
      const eSec = 1860638400;
      final sec = parseExpiryFromUrl('https://x.example.com/a?e=$eSec');
      final ms = parseExpiryFromUrl('https://x.example.com/a?e=${eSec * 1000}');
      expect(ms, sec);
      expect(ms, isNotNull);
    });

    test('e 参数太小/非数字不误判', () {
      expect(parseExpiryFromUrl('https://x.example.com/a?e=12345'), isNull);
      expect(parseExpiryFromUrl('https://x.example.com/a?e=abc'), isNull);
      expect(parseExpiryFromUrl('https://x.example.com/a'), isNull);
    });

    test('play_from 文案到期日', () {
      final r = playUrlExpiryOf(
        url: 'https://cdn.example.com/a.m3u8',
        source: 'GetAV 1080P·2028-12-17到期',
      );
      expect(r.expiresAt, DateTime(2028, 12, 17));
    });

    test('play_from 无时效标记', () {
      final r = playUrlExpiryOf(
        url: 'https://cdn.example.com/a.m3u8',
        source: 'GetAV 1080P·无时效',
      );
      expect(r.expiresAt, isNull);
      expect(r.noExpiry, isTrue);
    });

    test('无任何标记 = 无时效信息', () {
      final r = playUrlExpiryOf(
        url: 'https://cdn.example.com/a.m3u8',
        source: '8k影库',
      );
      expect(r.expiresAt, isNull);
      expect(r.noExpiry, isFalse);
    });

    test('假日期不认', () {
      expect(parseExpiryFromSource('某站·2028-02-30到期'), isNull);
      expect(parseExpiryMetaValue('2028-13-01'), isNull);
      expect(parseExpiryMetaValue(''), isNull);
      expect(parseExpiryMetaValue('未知'), isNull);
    });
  });

  group('多线路汇总', () {
    final now = DateTime(2027, 1, 1);

    test('没有有时效线路不显示', () {
      expect(
        summarizePlayExpiry(
          [
            playUrlExpiryOf(url: 'https://x/a.m3u8', source: 'GetAV·无时效'),
            playUrlExpiryOf(url: 'https://x/b.m3u8', source: ''),
          ],
          now: now,
        ),
        isNull,
      );
      expect(summarizePlayExpiry(const [], now: now), isNull);
    });

    test('多线路取最近到期日', () {
      final s = summarizePlayExpiry(
        [
          playUrlExpiryOf(url: '', source: 'A·2029-06-01到期'),
          playUrlExpiryOf(url: '', source: 'B·2028-12-17到期'),
        ],
        now: now,
      );
      expect(s!.nearestExpiry, DateTime(2028, 12, 17));
      expect(s.text, '本地链接 2028-12-17 到期');
      expect(s.expired, isFalse);
      expect(s.expiringSoon, isFalse);
      expect(s.hasNoExpiryLine, isFalse);
    });

    test('无时效线路共存带尾巴', () {
      final s = summarizePlayExpiry(
        [
          playUrlExpiryOf(url: '', source: 'GetAV 1080P·2028-12-17到期'),
          playUrlExpiryOf(url: '', source: 'GetAV 1080P·无时效'),
        ],
        now: now,
      );
      expect(s!.text, '本地链接 2028-12-17 到期 · 另有无时效线路');
      expect(s.hasNoExpiryLine, isTrue);
    });

    test('30 天内到期提醒，31 天不提醒，今天到期不算过期', () {
      final soon = summarizePlayExpiry(
        [playUrlExpiryOf(url: '', source: 'A·2027-01-31到期')],
        now: now,
      );
      expect(soon!.expiringSoon, isTrue);
      expect(soon.expired, isFalse);
      final far = summarizePlayExpiry(
        [playUrlExpiryOf(url: '', source: 'A·2027-02-01到期')],
        now: now,
      );
      expect(far!.expiringSoon, isFalse);
      final today = summarizePlayExpiry(
        [playUrlExpiryOf(url: '', source: 'A·2027-01-01到期')],
        now: now,
      );
      expect(today!.expired, isFalse);
      expect(today.expiringSoon, isTrue);
    });

    test('已过期显示已过期', () {
      final s = summarizePlayExpiry(
        [
          playUrlExpiryOf(url: '', source: 'A·2026-12-01到期'),
          playUrlExpiryOf(url: '', source: 'B·无时效'),
        ],
        now: now,
      );
      expect(s!.expired, isTrue);
      expect(s.expiringSoon, isFalse);
      expect(s.text, '本地链接 2026-12-01 已过期 · 另有无时效线路');
      expect(s.expiredCount, 1);
    });
  });

  group('删除过期判定', () {
    final now = DateTime(2027, 1, 1);

    test('只挑已过期：今天到期/30天内/无时效/无标记都不删', () {
      final indexes = expiredPlayLineIndexes(
        const [
          PlayLineExpiryInput(url: 'https://x/a', source: 'A·2026-12-31到期'),
          PlayLineExpiryInput(url: 'https://x/b', source: 'B·2027-01-01到期'),
          PlayLineExpiryInput(url: 'https://x/c', source: 'C·2027-01-20到期'),
          PlayLineExpiryInput(url: 'https://x/d', source: 'D·无时效'),
          PlayLineExpiryInput(url: 'https://x/e', source: '8k影库'),
          PlayLineExpiryInput(
            url: 'https://x/f',
            source: 'F',
            metaExpiresAt: '2026-06-01',
          ),
        ],
        now: now,
      );
      expect(indexes, [0, 5]);
    });

    test('e 参数过期也挑，汇总过期条数对位', () {
      final past = DateTime(2026, 1, 1).millisecondsSinceEpoch ~/ 1000;
      final lines = [
        PlayLineExpiryInput(url: 'https://x/a?e=$past', source: ''),
        const PlayLineExpiryInput(url: 'https://x/b', source: 'B·无时效'),
      ];
      expect(expiredPlayLineIndexes(lines, now: now), [0]);
      final s = summarizePlayExpiry(
        [
          for (final line in lines)
            playUrlExpiryOf(
              url: line.url,
              source: line.source,
              metaExpiresAt: line.metaExpiresAt,
            ),
        ],
        now: now,
      );
      expect(s!.expiredCount, 1);
    });
  });
}
