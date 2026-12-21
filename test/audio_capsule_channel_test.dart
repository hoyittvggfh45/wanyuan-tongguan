import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/native_player.dart';

const _methods = MethodChannel('fqapp/native_player');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<MethodCall> calls;

  setUp(() {
    calls = [];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_methods, (call) async {
      calls.add(call);
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_methods, null);
  });

  test('showAudioCapsule sends title, episode, cover and playing', () async {
    await NativePlayer.showAudioCapsule(
      title: '凡人修仙传',
      episode: '第1章',
      coverUrl: 'https://example.invalid/cover.jpg',
      playing: true,
    );
    expect(calls, hasLength(1));
    expect(calls.single.method, 'showAudioCapsule');
    expect(calls.single.arguments, {
      'title': '凡人修仙传',
      'episode': '第1章',
      'coverUrl': 'https://example.invalid/cover.jpg',
      'playing': true,
    });
  });

  test('hideAudioCapsule sends no arguments', () async {
    await NativePlayer.hideAudioCapsule();
    expect(calls, hasLength(1));
    expect(calls.single.method, 'hideAudioCapsule');
    expect(calls.single.arguments, isNull);
  });

  test('updateAudioCapsule sends the current state', () async {
    await NativePlayer.updateAudioCapsule(
      title: '凡人修仙传',
      episode: '第2章',
      playing: false,
    );
    expect(calls, hasLength(1));
    expect(calls.single.method, 'updateAudioCapsule');
    expect(calls.single.arguments, {
      'title': '凡人修仙传',
      'episode': '第2章',
      'coverUrl': '',
      'playing': false,
    });
  });

  test('capsule calls swallow platform errors', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_methods, (call) async {
      throw PlatformException(code: 'UNAVAILABLE');
    });
    // Must not throw: capsule calls are best-effort, like the
    // start/stopListenForeground calls.
    await NativePlayer.showAudioCapsule(title: 't', episode: 'e');
    await NativePlayer.hideAudioCapsule();
    await NativePlayer.updateAudioCapsule(title: 't', episode: 'e');
  });

  test('lock screen play/pause/seek dispatch to remote handler', () async {
    final actions = <String>[];
    final seeks = <Duration>[];
    NativePlayer.setRemoteCommandHandler(
      onAction: actions.add,
      onSeek: seeks.add,
    );
    addTearDown(NativePlayer.clearRemoteCommandHandler);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Future<void> send(Map<String, Object?> args) async {
      await messenger.handlePlatformMessage(
        'fqapp/native_player',
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('onNotificationAction', args),
        ),
        (_) {},
      );
    }

    await send({'action': 'pause'});
    await send({'action': 'play'});
    await send({'action': 'next'});
    await send({'action': 'seek', 'positionMs': 90500});
    expect(actions, ['pause', 'play', 'next']);
    expect(seeks, [const Duration(milliseconds: 90500)]);
  });
}
