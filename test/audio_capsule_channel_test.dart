import 'dart:io';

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
  test('lock screen mini player native contract stays visible', () {
    final service = File(
      'android/app/src/main/kotlin/com/hongmeng/fanqie/'
      'ListenKeepAliveService.kt',
    ).readAsStringSync();
    final plugin = File(
      'android/app/src/main/kotlin/com/hongmeng/fanqie/'
      'NativePlayerPlugin.kt',
    ).readAsStringSync();
    final manifest = File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsStringSync();

    // Fresh DEFAULT/public channel: an existing low/silent channel cannot
    // be repaired in place, so the lock-screen card needs a new channel id.
    expect(service, contains('listen_playback_v3'));
    expect(service, contains('IMPORTANCE_DEFAULT'));
    expect(
      service,
      contains('lockscreenVisibility = Notification.VISIBILITY_PUBLIC'),
    );
    expect(
      service,
      contains('deleteNotificationChannel(LEGACY_CHANNEL_ID_V2)'),
    );
    // Silent flag demotes the media card into the silent section on
    // Harmony/Zhuoyitong and hides the lock-screen mini player.
    expect(service, isNot(contains('.setSilent(true)')));
    expect(service, contains('MediaStyle()'));
    expect(service, contains('FOREGROUND_SERVICE_IMMEDIATE'));
    expect(
      service,
      contains('ComponentName(this, MediaButtonReceiver::class.java)'),
    );
    expect(manifest, contains('androidx.media.session.MediaButtonReceiver'));
    // Playback state must land before the notification is posted.
    final start = service.indexOf('syncWakeLock(isPlaying)');
    final sync = service.indexOf('syncPlaybackState(isPlaying', start);
    final build = service.indexOf(
      'val notification = buildNotification',
      start,
    );
    expect(sync, greaterThan(start));
    expect(build, greaterThan(sync));
    // Granting notification permission reposts a card that was hidden;
    // denying it does not permanently block re-asking in this process.
    expect(
      plugin,
      contains('ListenKeepAliveService.refreshActiveNotification()'),
    );
    expect(plugin, contains('notificationPermissionRequested = false'));
  });

  test('lock screen playback is never auto-paused or killed', () {
    final service = File(
      'android/app/src/main/kotlin/com/hongmeng/fanqie/'
      'ListenKeepAliveService.kt',
    ).readAsStringSync();
    final plugin = File(
      'android/app/src/main/kotlin/com/hongmeng/fanqie/'
      'NativePlayerPlugin.kt',
    ).readAsStringSync();
    final controller = File(
      'lib/services/audio_playback_controller.dart',
    ).readAsStringSync();
    final tts = File('lib/services/system_tts.dart').readAsStringSync();

    // Screen-off in the Zhuoyitong container tears down the virtual
    // audio route and fires BECOMING_NOISY; listen players are exempt
    // from the hard pause, video players still pause.
    expect(plugin, contains('if (playerInstance.audioOnly) return@forEach'));
    expect(
      plugin,
      contains(
        'setHandleAudioBecomingNoisy(!options.audioOnly && !options.preview)',
      ),
    );
    // 静音预览不接管音频焦点，离开听书界面逛列表不会把听书顶停。
    expect(plugin, contains('!options.preview'));
    // Foreground service survives task removal while playing, restarts
    // sticky if the system kills it, and re-asserts itself on its own
    // heartbeat without depending on the Dart isolate.
    expect(service, contains('if (!isPlaying) {'));
    expect(service, contains('return START_STICKY'));
    expect(service, contains('heartbeatHandler.postDelayed(this, 30_000L)'));
    expect(service, contains('PARTIAL_WAKE_LOCK'));
    // Dart watchdog re-plays after an involuntary pause (focus loss /
    // noisy) while the user intent is still to listen.
    expect(controller, contains('非自愿暂停看门狗'));
    expect(controller, contains('unawaited(_play(player, _generation))'));
    // TTS keep-alive follows intent, not the chapter-loading state, and
    // a background permanent focus loss retries instead of dying.
    expect(tts, contains('playing: wantPlay && error == null'));
    expect(tts, isNot(contains('playing: wantPlay && !loading')));
    expect(tts, contains('_focusLossRetryTimer'));
  });
}
