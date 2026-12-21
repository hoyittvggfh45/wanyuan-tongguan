// 启动播放就有字幕（2026-12-21 用户截图）：上一部 MIMK 的字幕
// 串到 8K 新片启动转圈画面。钉死：换片同步清上一部字幕（自动
// 字幕关着也清）、同片手动字幕不清、慢搜回来已换片不挂旧字幕。
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/subtitle_online.dart';
import 'package:shared_preferences/shared_preferences.dart';

MountedSubtitle _sample(String name) => MountedSubtitle(
  name: name,
  cues: const [SubtitleCue(Duration.zero, Duration(seconds: 5), '上一部字幕')],
);

class _SlowService extends OnlineSubtitleService {
  final gate = Completer<List<OnlineSubtitle>>();

  @override
  Future<List<OnlineSubtitle>> searchAll(String keyword) => gate.future;

  @override
  Future<MountedSubtitle> download(
    OnlineSubtitle sub, {
    String keyword = '',
  }) async => _sample(sub.title);
}

class _EmptyService extends OnlineSubtitleService {
  @override
  Future<List<OnlineSubtitle>> searchAll(String keyword) async => const [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AutoSubtitle.resetForTest();
    SubtitleSiteMemory.resetForTest();
    mountedSubtitle.value = null;
  });

  tearDown(() {
    mountedSubtitle.value = null;
  });

  test('换片清上一部字幕，自动字幕关着也清', () async {
    mountedSubtitle.value = _sample('MIMK-267');
    AutoSubtitle.noteMountedForTitle('MIMK-267');
    AutoSubtitle.enabled.value = false;
    await AutoSubtitle.autoMountForTitle('8K-5610017');
    expect(mountedSubtitle.value, isNull);
  });

  test('同片手动字幕不被清', () async {
    mountedSubtitle.value = _sample('手动字幕');
    AutoSubtitle.noteMountedForTitle('MIMK-267');
    AutoSubtitle.enabled.value = false;
    await AutoSubtitle.autoMountForTitle('MIMK-267 标题');
    expect(mountedSubtitle.value?.name, '手动字幕');
  });

  test('慢搜回来已换片，旧字幕不挂到新片', () async {
    final slow = _SlowService();
    final pending = AutoSubtitle.autoMountForTitle(
      'MIMK-267',
      service: slow,
    );
    // 让慢搜真正进入等待，再换到新片。
    await Future<void>.delayed(Duration.zero);
    await AutoSubtitle.autoMountForTitle(
      '8K-5610017',
      service: _EmptyService(),
    );
    slow.gate.complete(const [
      OnlineSubtitle(
        site: SubtitleSite.cat,
        id: '1',
        title: 'MIMK-267',
        lang: '简体',
        format: 'SRT',
      ),
    ]);
    await pending;
    expect(mountedSubtitle.value, isNull);
  });
}
