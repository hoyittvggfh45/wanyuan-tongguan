// 头像封面兜底测试（2027-01-01 用户令换链+封面兜底）：
// bcwni 死图床直接判定失效不发请求；头像候选全失败后取
// 作品封面显示，且封面不记头像成功账/黑名单。
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/actress/actress_avatar.dart';

// 1x1 JPEG 魔数头 + 填充（decodeAvatarBytes 只验魔数）。
final _jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, 0, 0]);

void main() {
  group('isDeadAvatarHostUrl', () {
    test('bcwni 本域与子域判死', () {
      expect(isDeadAvatarHostUrl('https://hlcl9.bcwni.com/a.jpg'), isTrue);
      expect(isDeadAvatarHostUrl('https://bcwni.com/a.jpg'), isTrue);
      expect(isDeadAvatarHostUrl('http://x.y.bcwni.com/a.jpg'), isTrue);
    });

    test('活图床与相似域名不判死', () {
      expect(
        isDeadAvatarHostUrl('https://static.worldstatic.com/a.jpg'),
        isFalse,
      );
      expect(isDeadAvatarHostUrl('https://c0.jdbstatic.com/a.jpg'), isFalse);
      expect(isDeadAvatarHostUrl('https://notbcwni.com/a.jpg'), isFalse);
      expect(isDeadAvatarHostUrl('https://bcwni.com.evil.com/a.jpg'), isFalse);
      expect(isDeadAvatarHostUrl(''), isFalse);
    });

    test('actressAvatarUrlUsable 对 bcwni 回 false', () {
      expect(actressAvatarUrlUsable('https://hlcl9.bcwni.com/a.jpg'), isFalse);
      expect(
        actressAvatarUrlUsable('https://static.worldstatic.com/a.jpg'),
        isTrue,
      );
    });
  });

  testWidgets('头像全失败后封面兜底出图，bcwni 不发请求', (tester) async {
    final fetched = <String>[];
    final store = ActressAvatarStore(
      read: () async => null,
      write: (_) async {},
    );
    final resolver = ActressAvatarResolver(
      store: store,
      javdbMapFetch: () async => const {},
      chaoliuMapFetch: () async => const {},
    );
    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox(
          width: 80,
          height: 80,
          child: ActressAvatarImage(
            name: '堀内始',
            candidates: const ['https://hlcl9.bcwni.com/avatar.jpg'],
            placeholder: const Text('堀'),
            resolver: resolver,
            fetchBytes: (url) async {
              fetched.add(url);
              return _jpeg;
            },
            coverFallback: () async => const [
              'https://static.worldstatic.com/cover.jpg',
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // bcwni 头像被跳过，只取了封面。
    expect(fetched, ['https://static.worldstatic.com/cover.jpg']);
    expect(find.byType(Image), findsOneWidget);
    // 封面不记头像成功账。
    expect(await store.goodUrlFor('堀内始'), isNull);
  });
}
