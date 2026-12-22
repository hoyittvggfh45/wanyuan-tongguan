import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/cover_url_expiry.dart';

String _signedUrl(
  String path,
  DateTime expiresUtc, {
  String host = 'p3-reading-sign.fqnovelpic.com',
  String sig = 'sig',
}) {
  final secs = expiresUtc.toUtc().millisecondsSinceEpoch ~/ 1000;
  return 'https://$host/$path?x-expires=$secs&x-signature=$sig';
}

void main() {
  final now = DateTime.utc(2026, 12, 21, 12, 0, 0);

  group('cover_url_expiry', () {
    test('parseCoverUrlExpiry parses Unix seconds and milliseconds', () {
      final target = DateTime.utc(2027, 2, 1, 0, 0, 0);
      final secs = target.millisecondsSinceEpoch ~/ 1000;
      expect(
        parseCoverUrlExpiry(
          'https://p3-reading-sign.fqnovelpic.com/a.heic?x-expires=$secs',
        ),
        target,
      );
      expect(
        parseCoverUrlExpiry(
          'https://p3-reading-sign.fqnovelpic.com/a.heic?x-expires=${target.millisecondsSinceEpoch}',
        ),
        target,
      );
      expect(parseCoverUrlExpiry('https://example.com/plain.jpg'), isNull);
      expect(
        parseCoverUrlExpiry('https://example.com/a.jpg?x-expires=invalid'),
        isNull,
      );
      expect(
        parseCoverUrlExpiry('https://example.com/a.jpg?x-expires=0'),
        isNull,
      );
      expect(parseCoverUrlExpiry('/local/cover.png?x-expires=$secs'), isNull);
    });

    test('isCoverUrlExpiredOrExpiring respects default 7-day window', () {
      expect(
        isCoverUrlExpiredOrExpiring(
          _signedUrl('a.heic', now.subtract(const Duration(seconds: 1))),
          now: now,
        ),
        isTrue,
      );
      expect(
        isCoverUrlExpiredOrExpiring(
          _signedUrl('a.heic', now.add(const Duration(days: 7))),
          now: now,
        ),
        isTrue,
      );
      expect(
        isCoverUrlExpiredOrExpiring(
          _signedUrl('a.heic', now.add(const Duration(days: 7, seconds: 1))),
          now: now,
        ),
        isFalse,
      );
      expect(
        isCoverUrlExpiredOrExpiring('https://example.com/a.jpg', now: now),
        isFalse,
      );
    });

    test('shouldReplaceShelfCover refreshes expired covers and avoids churn', () {
      final expired = _signedUrl(
        'book/a.heic',
        now.subtract(const Duration(days: 1)),
      );
      final expiringSoon = _signedUrl(
        'book/a.heic',
        now.add(const Duration(days: 3)),
      );
      final validSameAssetA = _signedUrl(
        'book/a.heic',
        now.add(const Duration(days: 30)),
        sig: 'old',
      );
      final validSameAssetB = _signedUrl(
        'book/a.heic',
        now.add(const Duration(days: 60)),
        sig: 'new',
      );
      final validDifferentAsset = _signedUrl(
        'book/b.heic',
        now.add(const Duration(days: 60)),
      );

      // Empty current -> always fill; empty/identical incoming -> never write.
      expect(shouldReplaceShelfCover('', validSameAssetA, now: now), isTrue);
      expect(shouldReplaceShelfCover(validSameAssetA, '', now: now), isFalse);
      expect(
        shouldReplaceShelfCover(validSameAssetA, validSameAssetA, now: now),
        isFalse,
      );

      // Local file cover is never overwritten by remote URL.
      expect(
        shouldReplaceShelfCover(
          '/data/covers/custom.png',
          validSameAssetB,
          allowReplaceValid: true,
          now: now,
        ),
        isFalse,
      );

      // Expired or expiring cover is replaced even when allowReplaceValid is false.
      expect(
        shouldReplaceShelfCover(expired, validSameAssetB, now: now),
        isTrue,
      );
      expect(
        shouldReplaceShelfCover(expiringSoon, validSameAssetB, now: now),
        isTrue,
      );
      // Expiring cover is NOT replaced by an older/equal expiry.
      expect(
        shouldReplaceShelfCover(
          expiringSoon,
          _signedUrl('book/a.heic', now.add(const Duration(days: 2))),
          now: now,
        ),
        isFalse,
      );
      // Never downgrade a valid cover to an already-expired URL.
      expect(
        shouldReplaceShelfCover(
          validSameAssetA,
          expired,
          allowReplaceValid: true,
          now: now,
        ),
        isFalse,
      );

      // Valid >7d cover with identical host+path avoids PosterCache key churn.
      expect(
        shouldReplaceShelfCover(
          validSameAssetA,
          validSameAssetB,
          allowReplaceValid: true,
          now: now,
        ),
        isFalse,
      );

      // Different host/path only replaces when allowReplaceValid is true.
      expect(
        shouldReplaceShelfCover(
          validSameAssetA,
          validDifferentAsset,
          allowReplaceValid: false,
          now: now,
        ),
        isFalse,
      );
      expect(
        shouldReplaceShelfCover(
          validSameAssetA,
          validDifferentAsset,
          allowReplaceValid: true,
          now: now,
        ),
        isTrue,
      );

      // Unsigned URL can be upgraded when allowReplaceValid is true.
      expect(
        shouldReplaceShelfCover(
          'https://example.com/old.jpg',
          validDifferentAsset,
          allowReplaceValid: false,
          now: now,
        ),
        isFalse,
      );
      expect(
        shouldReplaceShelfCover(
          'https://example.com/old.jpg',
          validDifferentAsset,
          allowReplaceValid: true,
          now: now,
        ),
        isTrue,
      );
    });
  });
}
