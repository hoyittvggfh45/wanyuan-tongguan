import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/platform_channel.dart';
import 'package:fqapp/services/inline_video_playback.dart';
import 'package:fqapp/services/screen_awake.dart';

/// 屏幕常亮账本：同一条窗口旗标被阅读页/播放页/短剧 feed 共用，
/// 谁都不能把别人的常亮顺手关掉（Android 侧 `FLAG_KEEP_SCREEN_ON`）。
void main() {
  final List<bool> calls = <bool>[];

  setUp(() {
    calls.clear();
    PlatformChannels.invoke = (String channel, String method, dynamic args) async {
      if (method == 'keepScreenOn') {
        calls.add(args is Map && args['on'] == true);
      }
      return null;
    };
  });

  tearDown(() {
    PlatformChannels.invoke = null;
    for (final String owner in <String>[
      'a',
      'b',
      ...List<String>.generate(4, (int i) => 'pad$i'),
    ]) {
      ScreenAwake.set(owner, false);
    }
  });

  test('第一个持有者开旗标，最后一个放下才关', () async {
    await ScreenAwake.set('a', true);
    expect(calls, <bool>[true]);
    expect(ScreenAwake.active, isTrue);

    await ScreenAwake.set('b', true);
    expect(calls, <bool>[true], reason: '已经开着就不必再动旗标');

    await ScreenAwake.set('a', false);
    expect(calls, <bool>[true], reason: 'b 还在播，不能关');

    await ScreenAwake.set('b', false);
    expect(calls, <bool>[true, false]);
    expect(ScreenAwake.active, isFalse);
  });

  test('同一个持有者重复设置不重复动旗标', () async {
    await ScreenAwake.set('a', true);
    await ScreenAwake.set('a', true);
    await ScreenAwake.set('a', true);
    expect(calls, <bool>[true]);
    await ScreenAwake.set('a', false);
    await ScreenAwake.set('a', false);
    expect(calls, <bool>[true, false]);
  });

  test('没开过就释放不会误发关旗标', () async {
    await ScreenAwake.set('a', false);
    expect(calls, isEmpty);
  });

  test('页内播放会话播放中持有常亮，暂停与销毁释放', () async {
    final session = InlineVideoPlayback();
    session.playing.value = true;
    await Future<void>.delayed(Duration.zero);
    expect(calls, <bool>[true]);
    expect(ScreenAwake.active, isTrue);
    session.playing.value = false;
    await Future<void>.delayed(Duration.zero);
    expect(calls, <bool>[true, false]);
    session.playing.value = true;
    await Future<void>.delayed(Duration.zero);
    await session.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(calls, <bool>[true, false, true, false]);
    expect(ScreenAwake.active, isFalse);
  });

  test('页面持有者名互不相同', () {
    final Set<String> owners = <String>{
      for (int i = 0; i < 4; i++) ScreenAwake.owner('page'),
    };
    expect(owners.length, 4);
  });
}
