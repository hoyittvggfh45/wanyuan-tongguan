import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/hotpatch_dex.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(HotPatchDex.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('dex ping 通回版本号', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'ping');
      return <String, Object?>{
        'version': 1,
        'features': ['display_refresh_rate'],
      };
    });
    expect(await HotPatchDex.ping(), 1);
  });

  test('旧补丁没带 dex 时 ping 回 null 不抛', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw MissingPluginException('no dex');
    });
    expect(await HotPatchDex.ping(), isNull);
  });

  test('dex 入口源码与合并打包口径在树里', () {
    final entry = File(
      'android/hotpatch-dex/src/com/hongmeng/hotpatch/Entry.java',
    ).readAsStringSync();
    expect(entry, contains('class Entry implements FlutterPlugin'));
    expect(entry, contains('fqapp/hotpatch_dex'));
    expect(entry, contains('fqapp/display_refresh_rate'));
    expect(entry, contains('fqapp/system_insets'));
    expect(entry, contains('pickBookFiles'));
    expect(entry, contains('pickBookFolder'));

    final buildScript = File(
      'scripts/build_hotpatch_dex.sh',
    ).readAsStringSync();
    expect(buildScript, contains('classes.dex'));

    final hotUpdate = File('scripts/hot_update.sh').readAsStringSync();
    expect(hotUpdate, contains('build_hotpatch_dex.sh'));
    expect(hotUpdate, contains('dex/classes.dex'));

    final workflow = File(
      '.github/workflows/android-apk.yml',
    ).readAsStringSync();
    expect(workflow, contains('hotpatch-dex/classes.dex'));
  });
}
