import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/drama_site_play.dart';
import 'package:fqapp/services/nonvideo_play.dart';
import 'package:fqapp/services/source_registry.dart' show ContentType;

void main() {
  test('核心阅读站按品类归类', () {
    expect(engineReadingKindOf('ximalaya'), 'audio');
    expect(engineReadingKindOf('tingyou'), 'audio');
    expect(engineReadingKindOf('69story'), 'novel');
    expect(engineReadingKindOf('kmh001'), 'comic');
  });

  test('红果撞名无阅读信号走短剧不进听书', () {
    // 2026-12-21 用户报红果怎么变成听书：hongguo 同时是短剧站
    // 与红果听书 id，分流只认 id 把短剧卡判 audio。无明确阅读
    // 入口信号时回 null 走视频详情；听书入口靠 readingCore 认。
    expect(isVideoReadingIdCollision('hongguo'), isTrue);
    expect(engineReadingKindOf('hongguo'), isNull);
    expect(isVideoReadingIdCollision('ximalaya'), isFalse);
  });

  test('换源按品类传形态信号，小说换源不落视频内核丢听书', () {
    expect(
      engineSwitchPreferKind({ContentType.novel, ContentType.mixed}),
      PlayUrlKind.novel,
    );
    expect(
      engineSwitchPreferKind({ContentType.comic, ContentType.mixed}),
      PlayUrlKind.pics,
    );
    expect(
      engineSwitchPreferKind({ContentType.audio, ContentType.mixed}),
      PlayUrlKind.audio,
    );
    expect(engineSwitchPreferKind({ContentType.mixed}), isNull);
  });

  test('不在阅读站表里的站回 null，仍走影视详情', () {
    expect(engineReadingKindOf('no_such_site_id'), isNull);
  });

  test('听书站常见的 m3u8 / 无扩展名直链按扩展名仍是视频，由站点品类定性', () {
    expect(classifyPlayUrl('https://a.example/index.m3u8'), PlayUrlKind.video);
    expect(
      classifyPlayUrl('https://a.example/stream/12345'),
      PlayUrlKind.video,
    );
    expect(classifyPlayUrl('https://a.example/1.mp3'), PlayUrlKind.audio);
    expect(classifyPlayUrl('novel://{"content":"x"}'), PlayUrlKind.novel);
    expect(classifyPlayUrl('pics://https://a.example/1.jpg'), PlayUrlKind.pics);
  });
}
