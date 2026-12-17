import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/cloud_drive/auto_offline.dart';
import 'package:fqapp/cloud_drive/cloud_115_offline.dart';

void main() {
  group('D28 详情自动离线逐条换链', () {
    ActressAutoOffline engine({
      required Future<Pan115SubmitResult> Function(String url) submit,
      Set<String> submitted = const {},
    }) {
      final marks = <String>{...submitted};
      return ActressAutoOffline(
        isEnabled: () async => true,
        isLoggedIn: () async => true,
        wasSubmitted: (fp) async => marks.contains(fp),
        markSubmitted: (fp) async => marks.add(fp),
        taskExists: (code, hash) async => false,
        driveHasFile: (code) async => false,
        submit: submit,
      );
    }

    const links = <OfflineLinkCandidate>[
      (name: 'a.mp4', url: 'magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'),
      (name: 'b.mp4', url: 'magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'),
      (name: 'c.mp4', url: 'magnet:?xt=urn:btih:cccccccccccccccccccccccccccccccccccccccc'),
    ];

    test('第一条被拒换第二条交成', () async {
      final tried = <String>[];
      final result = await engine(
        submit: (url) async {
          tried.add(url);
          return url.contains('aaaa')
              ? const Pan115SubmitResult(ok: false, message: '链接无效')
              : const Pan115SubmitResult(ok: true);
        },
      ).run(code: 'ABC-123', links: links);
      expect(result.outcome, AutoOfflineOutcome.submitted);
      expect(tried.length, 2);
      expect(result.chosenUrl, contains('bbbb'));
    });

    test('瞬时墙不换链烧池', () async {
      final tried = <String>[];
      final result = await engine(
        submit: (url) async {
          tried.add(url);
          return const Pan115SubmitResult(ok: false, message: '离线任务数已达上限');
        },
      ).run(code: 'ABC-123', links: links);
      expect(result.outcome, AutoOfflineOutcome.failed);
      expect(tried.length, 1);
    });

    test('最优条交过跳过该条、下一条照交', () async {
      final tried = <String>[];
      final result = await engine(
        submitted: {offlineLinkFingerprint(links.first.url)},
        submit: (url) async {
          tried.add(url);
          return const Pan115SubmitResult(ok: true);
        },
      ).run(code: 'ABC-123', links: links);
      expect(result.outcome, AutoOfflineOutcome.submitted);
      expect(tried.single, contains('bbbb'));
    });

    test('全部交过才判已提交', () async {
      final result = await engine(
        submitted: {
          for (final link in links) offlineLinkFingerprint(link.url),
        },
        submit: (url) async => const Pan115SubmitResult(ok: true),
      ).run(code: 'ABC-123', links: links);
      expect(result.outcome, AutoOfflineOutcome.alreadySubmitted);
    });

    test('重复任务认已交不换链', () async {
      final tried = <String>[];
      final result = await engine(
        submit: (url) async {
          tried.add(url);
          return const Pan115SubmitResult(ok: false, message: '任务已存在');
        },
      ).run(code: 'ABC-123', links: links);
      expect(result.outcome, AutoOfflineOutcome.alreadyInTasks);
      expect(tried.length, 1);
    });
  });
}
